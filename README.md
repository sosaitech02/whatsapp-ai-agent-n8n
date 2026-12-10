# WhatsApp AI Agent (n8n + Meta Cloud API + Supabase + Gemini)

[![Stack](https://img.shields.io/badge/n8n-2.49.7-EA4B71?logo=n8n&logoColor=white)](#stack-técnico)
[![Meta Cloud API](https://img.shields.io/badge/Meta%20Graph%20API-v25.0-0668E1?logo=meta&logoColor=white)](#arquitectura-del-sistema)
[![Supabase](https://img.shields.io/badge/Supabase-PostgreSQL%20%2B%20RLS-3ECF8E?logo=supabase&logoColor=white)](#seguridad-defense-in-depth)
[![Gemini](https://img.shields.io/badge/Google%20Gemini-3.5%20Flash--Lite%20%2F%203.8%20Flash-4285F4?logo=googlegemini&logoColor=white)](#flujo-de-workflows-01-a-05)
[![Cost](https://img.shields.io/badge/Costo%20Operativo-%240%2Fmes-16A34A)](#modalidad-de-operación-y-métricas-verificadas)

Agente conversacional multimodal de WhatsApp con arquitectura de producción desacoplada (**Inbox / Outbox + `FOR UPDATE SKIP LOCKED`**), diseñado como asistente oficial verificado del portafolio **[devfolio-core.vercel.app/es](https://devfolio-core.vercel.app/es)** y operado a costo **$0/mes** sobre Windows + Docker Desktop (WSL 2) + Cloudflare Quick Tunnel.

El sistema responde consultas técnicas y comerciales en texto e imagen con *closed-world grounding* contra una base de conocimiento canónica en PostgreSQL, detecta y desmiente afirmaciones falsas o capturas alteradas, neutraliza intentos de *prompt injection* / SQLi mediante defensa en profundidad, escala oportunidades reales a atención humana (*handover*) con alertas formales por Gmail y ofrece control administrativo seguro vía comandos `/bot` por WhatsApp.

---

## Arquitectura del Sistema

```mermaid
flowchart TD
    WA["Cliente WhatsApp"] -->|"Mensaje texto / imagen"| META_IN["Meta WhatsApp Cloud API (v25.0)<br/>POST + X-Hub-Signature-256"]
    META_IN --> CF["Cloudflare Quick Tunnel<br/>(cloudflared --protocol http2)"]
    CF --> CADDY["Caddy Proxy (127.0.0.1:8080)<br/>Solo /webhook/* y /webhook-test/*<br/>Resto -> HTTP 404"]

    CADDY -->|"GET /webhook/whatsapp"| WF01["01 - Meta Webhook Verification<br/>(timingSafeEqual -> 200 / 403)"]
    CADDY -->|"POST /webhook/whatsapp"| WF02["02 - WhatsApp Inbound<br/>(Raw Body HMAC-SHA256 -> 401 / 200)"]

    WF02 -->|"INSERT idempotente (UNIQUE wamid)<br/>antes del 200 OK"| DB[("Supabase PostgreSQL<br/>6 tablas wa_* con RLS (0 políticas públicas)<br/>wa_inbox | wa_conversations | wa_messages<br/>wa_outbox | wa_handover_alerts | wa_knowledge_base")]

    DB -->|"Poll 15s (FOR UPDATE SKIP LOCKED)"| WF03["03 - Inbox Processor<br/>/bot admin | Handover | Rate Limit<br/>Grounding KB | Guardrail JS"]
    WF03 -->|"Descarga media (<= 5 MB)"| META_MEDIA["Meta Graph API (v25.0)<br/>Media Download"]
    WF03 -->|"Texto + Visión (30s) / Fallback (60s)"| GEMINI["Google Gemini API<br/>Principal: gemini-3.5-flash-lite<br/>Fallback: gemini-3.8-flash"]
    WF03 -->|"Encolado atómico"| DB

    DB -->|"Poll 15s (FOR UPDATE SKIP LOCKED)"| WF04["04 - Outbox Dispatcher<br/>Clasificación 4xx/5xx + Backoff/DLQ"]
    WF04 -->|"POST /messages (System User Token)"| META_OUT["Meta WhatsApp Cloud API (v25.0)"]
    META_OUT --> WA

    DB -->|"Poll 30s (FOR UPDATE SKIP LOCKED)"| WF05["05 - Handover Email Notifier<br/>Escape HTML + Transcript 6 turnos"]
    WF05 -->|"SMTP SSL/TLS (puerto 465)"| GMAIL["Gmail SMTP<br/>Alerta formal de Handover"]
```

### Principios de Ingeniería Aplicados

- **Persistencia antes del ACK:** ningún `POST` de Meta recibe `200 OK` hasta validar criptográficamente `X-Hub-Signature-256` sobre los bytes crudos y persistir atómicamente en `wa_inbox`. Si PostgreSQL falla, se devuelve `5xx` para que Meta reintente sin pérdida de mensajes.
- **Desacoplamiento Inbox / Outbox / Alertas:** recepción, inferencia IA, entrega a Meta y notificaciones por correo viven en colas independientes con reclamo concurrente `FOR UPDATE SKIP LOCKED`, leases de 3 minutos para recuperación de huérfanos, backoff exponencial y *dead-letter* (`status = 'failed'` a los 5 intentos).
- **Cero ruido en colas vacías:** los 3 workers periódicos (`03`, `04`, `05`) envuelven el reclamo en `WITH dead_letter_candidates (... FOR UPDATE SKIP LOCKED) ... updated AS (UPDATE ... RETURNING ...) SELECT * FROM updated;` + `alwaysOutputData: false` + puerta `IF` explícita, evitando el ítem sintético `{ success: true }` de n8n Postgres v2.8 y ejecutando ciclos vacíos en `~185 ms` con `0` llamadas aguas abajo.

---

## Flujo de Workflows (`01` a `05`)

Todos los workflows están versionados en [`workflows/`](workflows/) sin secretos ni metadatos personales de cuenta:

| Workflow | Archivo | Trigger | Nodos | Responsabilidad y Garantías de Resiliencia |
| :--- | :--- | :--- | :---: | :--- |
| **`01 - Meta Webhook Verification`** | [`01-meta-webhook-verification.json`](workflows/01-meta-webhook-verification.json) | Webhook `GET /webhook/whatsapp` | 5 | Valida `hub.mode=subscribe` y `hub.verify_token` contra `$env.META_VERIFY_TOKEN` usando `Buffer` + `crypto.timingSafeEqual`. Responde `200 text/plain` (`hub.challenge`) o `403 Forbidden`. |
| **`02 - WhatsApp Inbound`** | [`02-whatsapp-inbound.json`](workflows/02-whatsapp-inbound.json) | Webhook `POST /webhook/whatsapp` | 9 | Lee bytes crudos (`getBinaryDataBuffer(0, 'data')`), valida HMAC-SHA256 con `$env.META_APP_SECRET` (`401` si falla), ignora eventos no entrantes con `200` y persiste mensajes reales en `wa_inbox` (`ON CONFLICT (wamid) DO NOTHING`) antes del `200 OK` (`5xx` en error de BD). |
| **`03 - Inbox Processor`** | [`03-inbox-processor.json`](workflows/03-inbox-processor.json) | Schedule `15 s` | 25 | Reclama lotes de `wa_inbox` (`SKIP LOCKED`, lease 3 min), enruta comandos `/bot` de administrador, aplica pausa de handover (24 h) y rate limit (`>8` msgs/5 min), descarga imágenes (`<= 5 MB` JPEG/PNG/WebP), consulta `gemini-3.5-flash-lite` (principal `30 s`) con failover a `gemini-3.8-flash` (`60 s`) usando `wa_knowledge_base` + últimos 10 turnos, ejecuta guardrail determinístico JS y registra atómicamente `wa_outbox`, `wa_messages`, pausa y `wa_handover_alerts`. |
| **`04 - Outbox Dispatcher`** | [`04-outbox-dispatcher.json`](workflows/04-outbox-dispatcher.json) | Schedule `15 s` | 9 | Reclama `wa_outbox` (`SKIP LOCKED`, lease 3 min), envía mensajes a Meta Graph API `v25.0` con credencial cifrada `httpBearerAuth`, guarda `meta_message_id` y clasifica errores transitorios (`429`/`5xx`/red → backoff exponencial) vs. permanentes (`4xx`/payload inválido/`attempts >= 5` → `failed`). |
| **`05 - Handover Email Notifier`** | [`05-handover-email-notifier.json`](workflows/05-handover-email-notifier.json) | Schedule `30 s` | 9 | Reclama `wa_handover_alerts` (`SKIP LOCKED`, lease 3 min), carga los últimos 6 turnos de `wa_messages`, escapa estrictamente HTML y cabeceras `\r\n`, envía correo corporativo vía `Gmail SMTP - Handover Alerts` (sin atribución de n8n) con recordatorio `/bot resume <telefono>` y aplica backoff (`2^attempts * 30s`) hasta DLQ (`attempts >= 5`). |

---

## Seguridad (*Defense-in-Depth*)

| Capa | Mecanismo Implementado |
| :--- | :--- |
| **Autenticación de Webhooks** | Validación HMAC-SHA256 sobre bytes crudos binarios (`getBinaryDataBuffer(0, 'data')`, nunca `JSON.stringify`) con comparación *timing-safe* (`crypto.timingSafeEqual`). |
| **Aislamiento de Red (Caddy)** | El editor de n8n escucha únicamente en `127.0.0.1:5678`. Caddy (`127.0.0.1:8080`) expone exclusivamente `/webhook/*` y `/webhook-test/*`; `/`, `/rest/*`, `/metrics` y `/settings` responden `404 Not Found` en texto plano. |
| **Base de Datos Blindada (RLS)** | Las 6 tablas `wa_*` en Supabase tienen `ENABLE ROW LEVEL SECURITY` con **`0` políticas públicas**, bloqueando acceso desde Data API (`anon`/`authenticated`) y restringiendo operaciones al rol de servicio Postgres. |
| **Prevención de SQL Injection** | Todas las consultas en `02`, `03`, `04` y `05` utilizan parámetros preparados (`$1..$N` mediante `queryReplacement`), jamás interpolación de texto de usuarios. |
| **Rate Limiting Anti-Abuso** | Verificación SQL previa a la IA (`>8` mensajes de usuario por número en ventana de 5 minutos → respuesta fija de enfriamiento con `0` llamadas a Gemini). |
| **Anti-Prompt Injection (Texto y Visión)** | Recorte estricto (`<= 1,000` chars de entrada y `<= 800` chars por turno de historial), encapsulación en `<user_input>...</user_input>` y bloque `SECURITY_POLICY` de máxima prioridad que trata texto e imágenes como datos no confiables. |
| **Guardrail Determinístico JS** | `Parse & Validate AI Response` audita cada respuesta antes de encolarla: bloquea sintaxis SQL, nombres internos de infraestructura, patrones de secretos (`AIza*`, `EAA*`, rutas locales), secuestro de handover y URLs fuera de la lista blanca dinámica generada desde `wa_knowledge_base` (con soporte de anclas `#fragment` seguras), registrando `guardrail_reason`. |
| **Anti-HTML & Header Injection** | `Build Formal Email` escapa `& < > " '` en absolutamente todos los campos del cliente/BD, elimina `\r\n` en el asunto e implementa guardia `return []` para impedir correos vacíos. |
| **Control Administrativo Estricto** | Comandos `/bot` (`status`, `list-paused`, `resume`, `pause`) restringidos por coincidencia exacta con `$env.ADMIN_PHONE_NUMBER` y regex estricto. Si un tercero escribe `/bot ...`, el sistema lo procesa como consulta normal sin revelar que existen comandos administrativos. |
| **Higiene de Secretos y Logs** | `.env` fuera de Git, credenciales cifradas en n8n con `N8N_ENCRYPTION_KEY`, redacción de tokens/keys en `last_error` y poda automática de ejecuciones (`EXECUTIONS_DATA_PRUNE=true`, `48 h`, máx. `2000`). |

---

## Stack Técnico

- **Orquestación local:** Docker Desktop (WSL 2), `n8n` versión fija (`2.49.7` con JS Task Runner) y `caddy:2-alpine`.
- **Túnel HTTPS:** Cloudflare Quick Tunnel (`cloudflared tunnel --protocol http2 --url http://127.0.0.1:8080`).
- **Canal:** Meta WhatsApp Cloud API (`v25.0`) con *System User Token* permanente.
- **Persistencia:** Supabase PostgreSQL (`Session Pooler`, puerto `5432`, SSL).
- **IA Multimodal:** Google Gemini API (`gemini-3.5-flash-lite` principal con `thinkingLevel: minimal` + `gemini-3.8-flash` fallback) con `responseSchema` JSON estricto.
- **Notificaciones Handover:** Gmail SMTP (`smtp.gmail.com:465`, SSL/TLS con App Password).

---

## Modalidad de Operación y Métricas Verificadas

- **Modalidad:** Local (Windows + Docker Desktop) + Cloudflare Quick Tunnel a costo **$0/mes**, ideal para demos en vivo, portafolio técnico y operación controlada.
- **Latencias reales medidas (GATE 10):**
  - Consulta de texto verificada (`gemini-3.5-flash-lite`): **`1.41 s`**.
  - Reconocimiento visual multimodal (`cover.webp`, `125 KB`, `gemini-3.5-flash-lite`): **`5.39 s`** (`verdict: verified`, `guardrail_triggered: false`).
  - Comando administrativo `/bot` (sin llamada a IA): **`~0.5 s`**.
  - Ciclo de polling en cola vacía (`03`, `04`, `05`): **`~185 ms`** con `0` ejecuciones aguas abajo.

---

## Estructura del Repositorio

```text
whatsapp-ai-agent-n8n/
├── docker-compose.yml                  # n8n (versión fija) + Caddy en red interna wa_internal
├── Caddyfile                           # Whitelist estricta /webhook/* y /webhook-test/*
├── .env.example                        # Plantilla de variables sin secretos
├── .gitignore                          # Excluye .env, datos locales y temporales
├── database/
│   ├── 001_initial_schema.sql          # wa_conversations, wa_inbox, wa_messages, wa_outbox + RLS
│   ├── 002_indexes.sql                 # Índices de colas, conversaciones e historial
│   ├── 003_outbox_backoff.sql          # next_attempt_at + índice parcial idx_wa_outbox_dispatch
│   ├── 004_knowledge_base.sql          # wa_knowledge_base con RLS (0 políticas públicas)
│   └── 005_handover_alerts.sql         # wa_handover_alerts con RLS + idx_wa_handover_alerts_dispatch
├── knowledge/
│   └── devfolio-core-kb.json           # Base de conocimiento canónica de devfolio-core
├── scripts/
│   ├── sync-kb.ps1                     # Sincroniza devfolio-core-kb.json -> Supabase (UTF-8 lossless)
│   └── update-tunnel-url.ps1           # Actualiza WEBHOOK_URL en .env, recrea n8n y verifica 403
├── workflows/
│   ├── 01-meta-webhook-verification.json
│   ├── 02-whatsapp-inbound.json
│   ├── 03-inbox-processor.json
│   ├── 04-outbox-dispatcher.json
│   └── 05-handover-email-notifier.json
├── docs/
│   ├── OPERATIONS_RUNBOOK.md           # Guía operativa diaria (Quick Tunnel, /bot, sync-kb, troubleshooting)
│   └── ARCHITECTURE_AND_ROADMAP.md     # Documento maestro de arquitectura, decisiones y Gates 0–11
└── README.md
```

---

## Inicio Rápido Reproducible

### 1. Requisitos previos
- Windows 10/11 con **WSL 2** y **Docker Desktop** instalados.
- **Git**, **PowerShell** y **Cloudflare `cloudflared`** (`winget install --id Cloudflare.cloudflared -e`).
- Cuentas gratuitas configuradas: proyecto en **Supabase**, app con WhatsApp en **Meta for Developers**, API Key en **Google AI Studio** y **App Password** de Gmail.

### 2. Clonar y generar `.env` local con clave de cifrado
```powershell
git clone https://github.com/sosaitech02/whatsapp-ai-agent-n8n.git
cd whatsapp-ai-agent-n8n

$bytes = New-Object byte[] 32
[Security.Cryptography.RandomNumberGenerator]::Create().GetBytes($bytes)
$key = [Convert]::ToBase64String($bytes)

(Get-Content .env.example -Raw).Replace("REEMPLAZAR_CON_UNA_CLAVE_ALEATORIA", $key) |
  Set-Content -Encoding UTF8 .env
```
Completa las variables en `.env` (fijando `N8N_VERSION=2.49.7`, `META_GRAPH_API_VERSION=v25.0`, credenciales de Supabase Session Pooler en puerto `5432`, secretos de Meta, `GEMINI_API_KEY`, `ADMIN_PHONE_NUMBER` en formato `50500000000` sin `+`, y `HANDOVER_ALERT_EMAIL`). Nunca subas `.env` a Git.

### 3. Aplicar migraciones SQL en Supabase (`001` a `005`)
Ejecuta en orden en el SQL Editor de Supabase (todos son idempotentes y activan RLS sin políticas públicas):
1. [`database/001_initial_schema.sql`](database/001_initial_schema.sql)
2. [`database/002_indexes.sql`](database/002_indexes.sql)
3. [`database/003_outbox_backoff.sql`](database/003_outbox_backoff.sql)
4. [`database/004_knowledge_base.sql`](database/004_knowledge_base.sql)
5. [`database/005_handover_alerts.sql`](database/005_handover_alerts.sql)

### 4. Levantar Docker y configurar credenciales cifradas en n8n
```powershell
docker compose up -d
docker compose ps
```
Abre el editor local en `http://localhost:5678` (jamás expuesto a Internet) y crea las **4 credenciales cifradas**:
1. **`Supabase Postgres - WA Agent`** (`Postgres`): host/puerto `5432` del *Session Pooler*, `SSL: Require`.
2. **`Meta WhatsApp Cloud API`** (`Header / Bearer Auth` → `httpBearerAuth`): *System User Token* permanente de Meta (sin prefijo `Bearer `).
3. **`Google Gemini API`** (`Header Auth` → `httpHeaderAuth`): Name `x-goog-api-key`, Value = tu `GEMINI_API_KEY`.
4. **`Gmail SMTP - Handover Alerts`** (`SMTP`): `smtp.gmail.com`, puerto `465`, SSL/TLS activado, tu correo Gmail y *App Password* de 16 caracteres.

### 5. Importar workflows, sincronizar KB y activar el Quick Tunnel
1. Importa los 5 archivos de [`workflows/`](workflows/) (`01` a `05`) en n8n, confirma las credenciales vinculadas y publícalos (`active: true`).
2. Carga la base de conocimiento en Supabase:
   ```powershell
   .\scripts\sync-kb.ps1
   ```
3. Abre el túnel HTTPS hacia Caddy en una terminal dedicada:
   ```powershell
   cloudflared tunnel --protocol http2 --url http://127.0.0.1:8080
   ```
4. En otra terminal, sincroniza la URL generada y verifica el enrutamiento:
   ```powershell
   .\scripts\update-tunnel-url.ps1 -TunnelUrl "https://<subdominio>.trycloudflare.com"
   ```
5. En **Meta for Developers → WhatsApp → Configuración**, pega la Callback URL devuelta (`https://<subdominio>.trycloudflare.com/webhook/whatsapp`), verifica con tu `META_VERIFY_TOKEN`, suscribe el campo `messages` y confirma que la WABA esté suscrita a la app (`POST /{waba_id}/subscribed_apps`).

---

## Documentación Operativa y de Arquitectura

- **[`docs/OPERATIONS_RUNBOOK.md`](docs/OPERATIONS_RUNBOOK.md):** Guía diaria de arranque en 3 pasos, referencia de comandos `/bot`, sincronización de la base de conocimiento, troubleshooting rápido y camino futuro a 24/7.
- **[`docs/ARCHITECTURE_AND_ROADMAP.md`](docs/ARCHITECTURE_AND_ROADMAP.md):** Especificación completa de arquitectura, decisiones técnicas documentadas y trazabilidad de los **11 Gates (Fases 0 a 11)**.
