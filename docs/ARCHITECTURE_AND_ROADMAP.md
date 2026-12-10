# WhatsApp AI Agent (n8n + Meta Cloud API + Supabase) — Arquitectura y Roadmap

> **Estado general del proyecto:** `COMPLETED (Production-Ready Local Stack)` — Fases 0 a 11 aprobadas (GATE 0 – GATE 11). Operación local (Windows + Docker Desktop + WSL 2) + Cloudflare Quick Tunnel a costo `$0/mes`.

## 1. Visión general y objetivo del sistema
Agente comercial de WhatsApp orientado a ingeniería de producción para los servicios de desarrollo de software a la medida de **Cruzmar Sosa** (León, Nicaragua). El sistema cumple dos responsabilidades principales:
1. **Atención comercial inteligente:** responder consultas sobre servicios, metodología y capacidades en un único mensaje claro y profesional.
2. **Captación y transferencia (*handover*):** identificar oportunidades reales de negocio (nombre, tipo de negocio, ubicación, necesidad), pausar automáticamente el bot cuando corresponda y notificar al responsable humano para tomar el control sin perder contexto.

### Principios de ingeniería obligatorios
- **Persistencia antes del ACK:** ningún evento `POST` de Meta recibe `200 OK` sin haberse validado criptográficamente (HMAC-SHA256) y persistido de forma duradera en `wa_inbox`.
- **Desacoplamiento recepción ↔ procesamiento:** el webhook solo valida, guarda y responde rápido; un procesador independiente reclama y atiende mensajes de forma concurrente y recuperable.
- **Separación Inbox / Outbox:** nunca confundir «mensaje recibido» con «respuesta entregada al cliente».
- **Superficie mínima expuesta:** el editor de n8n jamás se expone a Internet; únicamente las rutas `/webhook/*` y `/webhook-test/*` pasan por el proxy inverso Caddy hacia Cloudflare Tunnel.
- **Cero secretos en Git o exports:** ninguna credencial, token o secreto de Meta/Supabase/LLM vive en archivos JSON de workflows, código o documentación.
- **Gobernanza por Gates:** ninguna fase inicia hasta validar con evidencia real el Gate de la fase anterior.

---

## 2. Flujo secuencial del sistema

```text
Cliente WhatsApp (número autorizado de prueba)
  │
  ▼
Meta WhatsApp Cloud API (Webhook HTTPS POST + header X-Hub-Signature-256)
  │
  ▼
Cloudflare Tunnel (cloudflared → http://127.0.0.1:8080)
  │
  ▼
Caddy Proxy (:80)
  ├─ /webhook/* y /webhook-test/* ──► reverse_proxy n8n:5678
  └─ Cualquier otra ruta (/, /rest/*, /settings, /api/*) ──► HTTP 404
  │
  ▼
n8n — Workflow 02 (WhatsApp Inbound)
  1. Recibe POST con Raw Body activado
  2. Verifica firma HMAC-SHA256 con META_APP_SECRET (comparación timing-safe)
     └─ Inválida ──► HTTP 401 (FIN)
  3. Inserta evento atómicamente en Supabase `wa_inbox` (UNIQUE wamid)
     ├─ Error BD ──► HTTP 5xx (Meta reintenta sin pérdida de mensaje)
     └─ Insertado o duplicado ──► HTTP 200 OK a Meta
  │
  ▼
n8n — Workflow 03 (Message Processor — Schedule Trigger)
  1. Reclama registro pendiente con `FOR UPDATE SKIP LOCKED` → status = `processing`
     (incluye recuperación de registros atascados en `processing` por reinicios)
  2. Filtra tipo de evento (texto vs multimedia vs statuses sent/delivered/read)
  3. Crea/actualiza conversación en `wa_conversations` y revisa `bot_paused_until`
     └─ Pausado ──► guarda mensaje entrante en `wa_messages`, marca `processed` y NO responde
  4. Lee últimos 8 turnos cronológicos de `wa_messages` + perfil de lead
  5. Invoca LLM (Gemini o Groq) con `prompts/business-system-prompt.md` y valida JSON estricto:
     { reply, needs_human, handover_reason, lead: { name, business, location, need } }
  6. Registra respuesta en `wa_outbox` (`pending`) y envía 1 burbuja a Meta Graph API
  7. Actualiza `wa_outbox` (`sent` + `meta_message_id`), guarda turnos en `wa_messages`
     y marca `wa_inbox.status = 'processed'`
  │
  ▼
n8n — Workflow 04 (Human Handover — si `needs_human === true`)
  1. Persiste datos del lead en `wa_conversations`
  2. Fija `bot_paused_until = NOW() + INTERVAL '24 hours'` y `handover_reason`
  3. Envía notificación estructurada a Cruzmar (Gmail o Telegram)
  4. Provee mecanismo administrativo para consultar, responder y reactivar el bot
```

---

## 3. Stack y arquitectura técnica por componente

| Componente | Rol técnico | Restricciones / Seguridad |
| :--- | :--- | :--- |
| **Docker Desktop (WSL 2)** | Orquestación local de contenedores (`n8n` + `caddy`) en red interna `wa_internal`. | Puertos enlazados estrictamente a `127.0.0.1`. Imagen de `n8n` fijada a versión estable verificada (no `latest`). |
| **Caddy (`caddy:2-alpine`)** | Proxy inverso en `127.0.0.1:8080`. | Permite solo `/webhook/*` y `/webhook-test/*`; devuelve `404` a todo lo demás. |
| **Cloudflare Tunnel (`cloudflared`)** | Exposición HTTPS temporal (`trycloudflare.com`) hacia Caddy (`127.0.0.1:8080`) sin abrir puertos en router. | En producción/evolución se reemplaza por Named Tunnel con hostname fijo. |
| **n8n (Self-hosted)** | Orquestador de workflows (`01` a `05`) con editor local en `127.0.0.1:5678`. | `N8N_ENCRYPTION_KEY` estable, `NODE_FUNCTION_ALLOW_BUILTIN=crypto`, `N8N_PROXY_HOPS=1`, volumen persistente `n8n_data`, poda automática (`EXECUTIONS_DATA_PRUNE=true`, `48 h`, máx. `2000` ejecuciones). |
| **Meta WhatsApp Cloud API** | Canal oficial con número de prueba y número personal autorizado como destinatario (sin migrar el número personal). | Validación `GET` (`hub.verify_token` → `hub.challenge`) y validación `POST` (`X-Hub-Signature-256` sobre bytes crudos). |
| **Supabase (PostgreSQL)** | Fuente de verdad dedicada (`Session Pooler`, puerto `5432`, SSL). | 6 tablas con RLS activo sin políticas públicas: `wa_conversations`, `wa_inbox` (`UNIQUE wamid`, estados `received/processing/processed/failed/ignored`), `wa_messages` (memoria cronológica de últimos 10 turnos), `wa_outbox` (`pending/sending/sent/failed`), `wa_handover_alerts` (`pending/sending/sent/failed`) y `wa_knowledge_base` (KB verificada `devfolio-core`). |
| **Google Gemini API (`3.5 Flash-Lite` / `3.8 Flash`)** | Motor LLM multimodal (texto + visión) vía HTTP Request con credencial cifrada `Google Gemini API` (`httpHeaderAuth`, header `x-goog-api-key`) y `responseSchema` JSON estricto. | `gemini-3.5-flash-lite` principal para texto y visión (`500` RPD, `thinkingLevel: minimal`, `30 s`) con fallback automático a `gemini-3.8-flash` (`60 s`, pensamiento nativo), grounding de mundo cerrado contra `wa_knowledge_base` y blindaje Defense-in-Depth de 4 capas. |
| **Gmail SMTP (`emailSend`)** | Canal formal de alertas de handover humano desde `05 - Handover Email Notifier`. | Credencial cifrada `Gmail SMTP - Handover Alerts` (`smtp.gmail.com:465`, SSL/TLS), escape estricto anti-HTML-injection, historial reciente de 6 turnos y cola duradera con backoff/DLQ. |

> **Nota técnica (Meta Cloud API):** Versión de Graph API fijada en `v25.0`. Tras verificar el callback webhook en el panel de la app, es obligatorio suscribir la WABA a la app (`POST /{waba_id}/subscribed_apps`) para recibir mensajes reales de WhatsApp. En **Fase 8** se migró el token temporal a un **System User Token permanente** almacenado en la credencial cifrada `Meta WhatsApp Cloud API` (`httpBearerAuth`). Recordatorio de seguridad para **Fase 10 / pre-producción**: rotar `META_APP_SECRET`.

> **Nota técnica (n8n 2.49.7 — JS Task Runner):** En nodos `Code` (JavaScript), las variables de entorno se leen mediante `$env.*` (nunca `process.env`) y el cuerpo crudo para validación HMAC se obtiene con `this.helpers.getBinaryDataBuffer(0, 'data')` + `Buffer` + `crypto.timingSafeEqual`.

> **Nota técnica (Workflow 03 — Concurrencia e Idempotencia):** `03 - Inbox Processor` opera con los estados reales `processed`/`failed` de `wa_inbox`, evalúa handover humano mediante `bot_paused_until > NOW()`, recupera jobs huérfanos en `'processing'` usando un lease de 3 minutos en `next_attempt_at`, y garantiza idempotencia doble mediante `UNIQUE (wamid_inbound)` en `wa_outbox` y `UNIQUE (wamid)` en `wa_messages`.

> **Nota técnica (Workflow 04 — Outbox Dispatcher, Fase 7):** `04 - Outbox Dispatcher` apoya su cola con la migración aditiva `database/003_outbox_backoff.sql` (`next_attempt_at` + índice parcial `idx_wa_outbox_dispatch`), reclama lotes con `FOR UPDATE SKIP LOCKED` y lease de 3 minutos, aísla `META_ACCESS_TOKEN` en la credencial cifrada `Meta WhatsApp Cloud API` (`httpBearerAuth`) mientras solo `META_PHONE_NUMBER_ID` y `META_GRAPH_API_VERSION` se inyectan en `docker-compose.yml`, clasifica errores transitorios (`429`/`5xx`/red → backoff exponencial) vs. permanentes (`4xx`/payload inválido/`attempts >= 5` → `failed`), y fue validado extremo a extremo en vivo (`WhatsApp → 02 → 03 → 04 → WhatsApp`).

> **Nota técnica (Fase 8 — Cerebro Multimodal Gemini, KB `devfolio-core` y Defense-in-Depth):**
> - **Base de conocimiento canónica:** `knowledge/devfolio-core-kb.json` cargada en `wa_knowledge_base` (`key = 'devfolio-core'`) mediante la migración idempotente `database/004_knowledge_base.sql` (RLS activo y `0` políticas públicas).
> - **Modelos activos verificados en Google AI Studio:** `gemini-3.6-flash` (principal, `thinkingLevel: minimal`) con failover automático a `gemini-3.5-flash-lite`, ambos con `responseMimeType: "application/json"` y `responseSchema` estricto (`reply`, `verdict`, `needs_handover`, `handover_reason`).
> - **Visión multimodal real:** descarga binaria desde Meta Graph API `v25.0` (`Get Meta Media URL` → `Download Meta Media Binary` → `Encode Image for Gemini` con `getBinaryDataBuffer(0, 'data')`, validación JPEG/PNG/WebP y límite `5 MB`).
> - **Blindaje Defense-in-Depth (4 capas):** (1) Rate Limit SQL en `Upsert Conversation & Load Context` (`>8` mensajes de usuario en 5 min → respuesta fija de cooldown con `0` llamadas a Gemini); (2) recorte de entrada (`<= 1,000` chars) e historial (`<= 800` chars/turno), delimitadores `<user_input>` y bloque `SECURITY_POLICY` anti-injection textual y visual; (3) guardrail determinístico JS en `Parse & Validate AI Response` con bloqueo de SQL/infra/secretos/secuestro de handover, lista blanca dinámica de URLs y anclas `#fragment` sobre rutas oficiales de la KB, y campo de auditoría `guardrail_reason`; (4) aislamiento estricto de `last_error` con redacción de tokens/keys.
> - **Credencial permanente de Meta:** migrado a **System User Token permanente** en la credencial `Meta WhatsApp Cloud API`.

> **Nota técnica (Fase 9 — Handover Formal por Gmail, Comandos Admin `/bot`, Enrutamiento Dinámico e Higiene):**
> - **Cola duradera de alertas (`database/005_handover_alerts.sql`):** tabla `wa_handover_alerts` con RLS activo (`0` políticas públicas) e índice parcial `idx_wa_handover_alerts_dispatch` sobre `(next_attempt_at, created_at) WHERE status IN ('pending', 'sending')`. `03 - Inbox Processor` registra la alerta atómicamente en la misma CTE que pausa `wa_conversations` (`ON CONFLICT (wamid_inbound) DO NOTHING`).
> - **Notificador formal (`05 - Handover Email Notifier`, ID `96lb7jCXMxLFaYQp`):** worker cada 30 s con `FOR UPDATE SKIP LOCKED`, credencial cifrada `Gmail SMTP - Handover Alerts` (`smtp`, `appendAttribution: false`), escape HTML estricto (`& < > " '`) y sanitización de cabeceras `\r\n` sobre todos los campos no confiables, historial reciente de 6 turnos, recordatorio operativo `/bot resume <phone>`, y backoff exponencial (`2^attempts * 30s`) hasta DLQ (`attempts >= 5`).
> - **Comandos administrativos `/bot`:** evaluados antes de handover y rate limit exclusivamente para coincidencia exacta con `$env.ADMIN_PHONE_NUMBER` (`status`, `list-paused`, `resume <phone>`, `pause <phone> [1-168]`) con SQL 100 % parametrizado y `0` llamadas a Gemini; terceros que envían `/bot ...` siguen el flujo normal sin revelar la existencia de comandos admin.
> - **Higiene Docker y operación KB:** `docker-compose.yml` habilita `EXECUTIONS_DATA_PRUNE=true`, `EXECUTIONS_DATA_MAX_AGE=48` y `EXECUTIONS_DATA_PRUNE_MAX_COUNT=2000`; `scripts/sync-kb.ps1` valida y sincroniza `knowledge/devfolio-core-kb.json` hacia `wa_knowledge_base` leyendo `.env` en memoria con transferencia UTF-8 lossless.
> - **Enrutamiento dinámico de modelos en `03`:** texto → `gemini-3.5-flash-lite` (500 RPD, `thinkingLevel: minimal`, `maxOutputTokens: 1024`) con fallback `gemini-3.8-flash`; visión → `gemini-3.8-flash` (pensamiento nativo sin `thinkingConfig`, ya que rechaza `minimal` con HTTP 400, `maxOutputTokens: 2048`) con fallback `gemini-3.5-flash-lite`. *Hallazgo de UAT en vivo (`Exec #3059`):* en capturas de pantalla completas `gemini-3.8-flash` superó el timeout de `45 s` y el failover automático a `gemini-3.5-flash-lite` resolvió el reconocimiento visual de `#projects` en `1.92 s` (`verdict = 'verified'`); en Fase 10 se evaluará ajustar timeout o estrategia de visión.
> - **Corrección estructural Postgres v2.8 en `03`, `04` y `05`:** en n8n Postgres v2.8, un `UPDATE ... RETURNING` con `0` filas emite `{ success: true }` aun con `alwaysOutputData: false`. Los tres workers se estandarizaron envolviendo el reclamo en `WITH dead_letter_candidates (... FOR UPDATE SKIP LOCKED) ... updated AS (UPDATE ... RETURNING ...) SELECT * FROM updated;` + `alwaysOutputData: false` + puerta `IF` explícita (`Has Valid Inbox Item?` / `Has Valid Outbox Item?` / `Has Valid Alert?`), garantizando salida `[]`, `~185 ms/ciclo` y `0` ejecuciones aguas abajo con colas vacías.

> **Nota técnica (Fase 10 — Optimización de Visión, Helper Quick Tunnel y Auditoría de Hardening):**
> - **Optimización de latencia de visión en `03` (`b37e85b7-e615-40a5-9992-c6aa34afa455`):** `gemini-3.5-flash-lite` fijado como modelo principal tanto para **texto** como para **imagen** (`500` RPD, `thinkingLevel: minimal`, `maxOutputTokens: 1024`, timeout `30 s`), con `gemini-3.8-flash` como fallback automático (`maxOutputTokens: 2048`, pensamiento nativo sin `thinkingConfig`, timeout `60 s`). Latencia real de visión verificada sobre `cover.webp` (`125 KB`): **`5.39 s`** (`HTTP 200`, `verdict = 'verified'`, `guardrail_triggered = false`), eliminando el timeout previo de `45 s`.
> - **Helper operativo diario (`scripts/update-tunnel-url.ps1`):** valida estrictamente `^https://[a-z0-9.-]+/?$`, actualiza solo `WEBHOOK_URL=` en `.env` sin imprimir secretos, recrea `n8n`, espera `200` en `/healthz`, verifica `GET <CallbackUrl>` (`HTTP 403` vía túnel/Caddy con fallback DNS `1.1.1.1`) y recuerda iniciar `cloudflared` con `--protocol http2`.
> - **Auditoría de hardening aprobada:** perímetro Caddy `:8080` bloquea `/`, `/rest/settings` y `/metrics` con `404` texto plano; `6/6` tablas `wa_*` en Supabase con `rowsecurity = true` y `0` políticas públicas + índices parciales de `002`/`003`/`005`; pruning SQLite activo (`EXECUTIONS_DATA_PRUNE=true`, `48 h`, `2000` máx., `851` ejecuciones marcadas `soft_deleted`); `0` secretos filtrados en el repositorio (`git ls-files .env` vacío); y batería de regresión E2E de `01`–`05` (`01` GET, `02` HMAC/idempotencia, `03` texto/visión/Red-Team/handover/`/bot resume`, y silencio en colas vacías de `03`/`04`/`05`) 100 % en verde.

> **Nota técnica (Supabase SSL):** La conexión local desde n8n utiliza `Session Pooler` (puerto `5432`) con `SSL: Require` e `Ignore SSL Issues: true` como workaround temporal de certificado en entorno local Windows + Docker; si se despliega en VPS/nube productiva, habilitar verificación estricta con el CA Certificate oficial de Supabase y rotar `META_APP_SECRET`.

---

## 4. Estructura esperada del repositorio

```text
whatsapp-ai-agent-n8n/
├── docker-compose.yml              # n8n (versión fija) + Caddy en red wa_internal
├── Caddyfile                       # Whitelist estricta /webhook/* y /webhook-test/*
├── .env                            # Secretos locales (NUNCA versionado)
├── .env.example                    # Plantilla de variables sin secretos
├── .gitignore                      # Bloquea .env, datos locales y temporales
├── database/
│   ├── 001_initial_schema.sql      # Tablas wa_conversations, wa_inbox, wa_messages, wa_outbox
│   ├── 002_indexes.sql             # Índices de cola, historial y conversaciones
│   ├── 003_outbox_backoff.sql      # Columna next_attempt_at e índice parcial idx_wa_outbox_dispatch
│   ├── 004_knowledge_base.sql      # Tabla wa_knowledge_base con RLS (0 políticas públicas)
│   └── 005_handover_alerts.sql     # Cola duradera wa_handover_alerts con RLS e índice parcial
├── knowledge/
│   └── devfolio-core-kb.json       # Base de conocimiento canónica verificada de devfolio-core
├── scripts/
│   ├── sync-kb.ps1                 # Sincronizador operativo de KB hacia Supabase (UTF-8 lossless)
│   └── update-tunnel-url.ps1       # Helper diario de Quick Tunnel (.env + recreación n8n + check 403)
├── workflows/                      # Exportaciones reales desde n8n (nunca JSON vacíos)
│   ├── 01-meta-webhook-verification.json
│   ├── 02-whatsapp-inbound.json
│   ├── 03-inbox-processor.json
│   ├── 04-outbox-dispatcher.json
│   └── 05-handover-email-notifier.json
├── docs/
│   ├── ARCHITECTURE_AND_ROADMAP.md # Documento maestro de contexto y Gates 0–11 (este archivo)
│   └── OPERATIONS_RUNBOOK.md       # Guía operativa diaria (Quick Tunnel, /bot, sync-kb, troubleshooting)
└── README.md                       # Documentación de portafolio, arquitectura Mermaid e inicio rápido
```

---

## 5. Roadmap completo de Fases y Gates

| Fase | Qué se construye | Criterio de validación del Gate | Estado |
| :---: | :--- | :--- | :---: |
| **0** | Verificación WSL 2/Docker/Git, estructura de carpetas, `.gitignore`, `.env.example`, `.env` con `N8N_ENCRYPTION_KEY` y primer commit. | **GATE 0:** Versiones verificadas, `docker ps` activo, `.env` ignorado y commit inicial limpio (`99d8209`). | `APPROVED` |
| **1** | Fijar versión estable de n8n, `docker-compose.yml`, `Caddyfile`, levantamiento de contenedores y cuenta owner local. | **GATE 1:** `n8n` y `caddy` en `Up`, editor accesible solo en `http://localhost:5678`, `http://localhost:8080/` y `/rest/settings` devuelven `404`, volumen `n8n_data` persiste tras reinicio. | `APPROVED` |
| **2** | Instalación de `cloudflared`, Quick Tunnel hacia `http://localhost:8080`, actualización de `WEBHOOK_URL` y recreación de `n8n`. | **GATE 2:** URL HTTPS pública responde `404` en `/` (editor protegido) y alcanza rutas `/webhook/*` de n8n. | `APPROVED` |
| **3** | Proyecto dedicado en Supabase, scripts SQL (`wa_conversations`, `wa_inbox`, `wa_messages`, `wa_outbox` + índices) y credencial Postgres SSL en n8n. | **GATE 3:** Consulta de conectividad y verificación de las 4 tablas `wa_*` exitosa desde n8n. | `APPROVED` |
| **4** | App en Meta for Developers, WhatsApp API Setup, autorización de número personal como destinatario de prueba, `App Secret`, `Verify Token`, `Phone Number ID` y token temporal en `.env`. | **GATE 4:** Credenciales de prueba completas en `.env` y número personal verificado como destinatario sin migrar cuenta personal. | `APPROVED` |
| **5** | Workflows `01` (GET verification) y `02` (POST con Raw Body, verificación HMAC-SHA256 real en ejecución e inserción atómica en `wa_inbox` antes del `200 OK`). | **GATE 5:** Meta valida callback GET (`200` + `hub.challenge`, `403` si falla); POST rechaza firmas inválidas (`401`), persiste válidos en `wa_inbox` y deduplica `wamid`. | `APPROVED` |
| **6** | Workflow `03 - Inbox Processor` (Schedule Trigger 15s, reclamo `FOR UPDATE SKIP LOCKED`, lease de 3 min en `next_attempt_at`, upsert `wa_conversations`/`wa_messages`, handover por `bot_paused_until > NOW()`, cola `wa_outbox` idempotente y backoff/DLQ). | **GATE 6:** 4/4 pruebas (IA, handover, concurrencia sin colisiones y backoff/DLQ) + integración real en vivo `02 → 03` (`processed` / `wa_outbox pending`). | `APPROVED` |
| **7** | **Walking Skeleton — `04 - Outbox Dispatcher`:** migración `database/003_outbox_backoff.sql` (`next_attempt_at` + `idx_wa_outbox_dispatch`), reclamo `FOR UPDATE SKIP LOCKED` con lease de 3 min, envío a Meta Graph API (`v25.0`) con `META_ACCESS_TOKEN` aislado en la credencial cifrada `Meta WhatsApp Cloud API` (`httpBearerAuth`) y solo `META_PHONE_NUMBER_ID`/`META_GRAPH_API_VERSION` en `docker-compose.yml`, clasificación transitorio (`429`/`5xx`/red) vs. permanente (`4xx`) con backoff/DLQ. | **GATE 7:** Validación técnica (concurrencia, backoff, lease huérfano, `4xx`/DLQ) + ciclo completo en vivo WhatsApp → `02` → `03` → `04` → WhatsApp confirmado en `+505 8427-2759` con `meta_message_id` registrado en `wa_outbox`. | `APPROVED` |
| **8** | **Cerebro Multimodal Gemini + KB `devfolio-core` + Defense-in-Depth:** `knowledge/devfolio-core-kb.json` + `database/004_knowledge_base.sql` (`wa_knowledge_base` con RLS), `gemini-3.6-flash` (`thinkingLevel: minimal`) + failover automático `gemini-3.5-flash-lite` con `responseSchema` estricto, memoria de últimos 10 turnos, visión multimodal Meta Graph API `v25.0` (JPEG/PNG/WebP `<= 5 MB`), blindaje de 4 capas (Rate Limit SQL `>8/5m`, `<user_input>` + `SECURITY_POLICY`, guardrail determinístico JS con lista blanca dinámica de URLs/anclas y `guardrail_reason`, aislamiento `last_error`) y migración a System User Token permanente. | **GATE 8:** 6/6 pruebas funcionales, 6/6 Red-Team, 8/8 pruebas unitarias del guardrail con anclas `#fragment`, y UAT completo en vivo desde WhatsApp `+505 8427-2759` (texto, mentiras, memoria EN, visión real `#experience` y captura ajena, audio, ataque Red-Team vivo y handover + silencio). | `APPROVED` |
| **9** | **Handover Formal por Gmail, Comandos Admin `/bot`, Enrutamiento Dinámico e Higiene:** migración `database/005_handover_alerts.sql` (RLS), workflow `05 - Handover Email Notifier` (`96lb7jCXMxLFaYQp`, SMTP cifrado + escape anti-HTML-injection + transcript + backoff/DLQ), comandos `/bot` restringidos por `$env.ADMIN_PHONE_NUMBER` (`status`, `list-paused`, `resume`, `pause`), poda Docker (`EXECUTIONS_DATA_PRUNE=true`, `48 h`, `2000`), `scripts/sync-kb.ps1`, enrutamiento dinámico `gemini-3.5-flash-lite` (texto) / `gemini-3.8-flash` (visión/fallback) y corrección `SELECT * FROM updated;` + puerta `IF` en `03`, `04` y `05`. | **GATE 9:** 3/3 pruebas controladas (handover + escape HTML en Gmail, admin vs. tercero no autorizado, `SKIP LOCKED`/DLQ), prueba de silencio en colas vacías (`0` ítems / `0` correos en `03`/`04`/`05`) y UAT en vivo desde `+505 8427-2759` (`/bot status`, `/bot help`, handover con correo `sent` único, `/bot list-paused`, `/bot resume` y visión de `#projects`). | `APPROVED` |
| **10** | **Endurecimiento Final, Optimización de Visión, Helper Quick Tunnel y Regresión E2E:** optimización de `03` (`gemini-3.5-flash-lite` principal para texto + imagen `30 s`, `gemini-3.8-flash` fallback `60 s`), helper `scripts/update-tunnel-url.ps1` para operación diaria en local (`--protocol http2`), auditoría de perímetro Caddy `:8080`, verificación RLS en `6/6` tablas `wa_*`, poda SQLite activa (`EXECUTIONS_DATA_PRUNE=true`), escaneo global de `0` secretos y regresión E2E integral de `01`–`05`. | **GATE 10:** Visión verificada en `5.39 s` sobre `cover.webp` (`verified`, sin guardrail), validación sintáctica/negativa de `update-tunnel-url.ps1`, hardening check 100 % PASS (`0` secretos en repo) y regresión E2E completa `01`–`05` + silencio en colas vacías en verde. | `APPROVED` |
| **11** | **Documentación Final, Runbook Operativo y Cierre del Proyecto:** redacción de `README.md` de nivel portafolio (arquitectura Mermaid, tabla `01`–`05`, matriz *Defense-in-Depth*, métricas reales e inicio rápido reproducible), creación de `docs/OPERATIONS_RUNBOOK.md` (arranque diario en 3 pasos con Quick Tunnel `--protocol http2`, comandos `/bot`, `sync-kb.ps1`, troubleshooting y anexo 24/7) y auditoría final de `0` secretos en todo el repositorio. | **GATE 11:** Repositorio 100 % reproducible, documentación fiel a los archivos reales, `0` secretos filtrados y proyecto cerrado formalmente (`COMPLETED`). | `APPROVED` |
