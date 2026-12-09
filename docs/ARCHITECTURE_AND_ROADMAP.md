# WhatsApp AI Agent (n8n + Meta Cloud API + Supabase) — Arquitectura y Roadmap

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
| **n8n (Self-hosted)** | Orquestador de workflows (`01` a `04`) con editor local en `127.0.0.1:5678`. | `N8N_ENCRYPTION_KEY` estable, `NODE_FUNCTION_ALLOW_BUILTIN=crypto`, `N8N_PROXY_HOPS=1`, volumen persistente `n8n_data`. |
| **Meta WhatsApp Cloud API** | Canal oficial con número de prueba y número personal autorizado como destinatario (sin migrar el número personal). | Validación `GET` (`hub.verify_token` → `hub.challenge`) y validación `POST` (`X-Hub-Signature-256` sobre bytes crudos). |
| **Supabase (PostgreSQL)** | Fuente de verdad dedicada (`Session Pooler`, puerto `5432`, SSL). | 5 tablas con RLS activo sin políticas públicas: `wa_conversations`, `wa_inbox` (`UNIQUE wamid`, estados `received/processing/processed/failed/ignored`), `wa_messages` (memoria cronológica de últimos 10 turnos), `wa_outbox` (`pending/sending/sent/failed`) y `wa_knowledge_base` (KB verificada `devfolio-core`). |
| **Google Gemini API (`3.6 Flash` / `3.5 Flash-Lite`)** | Motor LLM multimodal (texto + visión) vía HTTP Request con credencial cifrada `Google Gemini API` (`httpHeaderAuth`, header `x-goog-api-key`) y `responseSchema` JSON estricto. | Grounding de mundo cerrado contra `wa_knowledge_base`, failover automático a `gemini-3.5-flash-lite` y blindaje determinístico Defense-in-Depth de 4 capas. |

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

> **Nota técnica (Supabase SSL):** La conexión local desde n8n utiliza `Session Pooler` (puerto `5432`) con `SSL: Require` e `Ignore SSL Issues: true` como workaround temporal de certificado; la verificación estricta mediante el CA Certificate oficial de Supabase queda pendiente para la **Fase 10 (Seguridad)**.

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
│   └── 004_knowledge_base.sql      # Tabla wa_knowledge_base con RLS (0 políticas públicas)
├── knowledge/
│   └── devfolio-core-kb.json       # Base de conocimiento canónica verificada de devfolio-core
├── workflows/                      # Exportaciones reales desde n8n (nunca JSON vacíos)
│   ├── 01-meta-webhook-verification.json
│   ├── 02-whatsapp-inbound.json
│   ├── 03-inbox-processor.json
│   └── 04-outbox-dispatcher.json
├── prompts/
│   └── business-system-prompt.md   # System Prompt versionado y reglas anti-injection
├── docs/
│   ├── ARCHITECTURE_AND_ROADMAP.md # Documento maestro de contexto (este archivo)
│   ├── ARCHITECTURE.md
│   ├── INSTALLATION.md
│   ├── ENVIRONMENT.md
│   ├── SECURITY.md
│   ├── TESTING.md
│   └── OPERATIONS.md
└── README.md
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
| **9** | Persistencia de leads, activación de `bot_paused_until`, notificación a Cruzmar (Gmail/Telegram), workflow de handover/reactivación administrativa y poda automática de ejecuciones en Docker (`EXECUTIONS_DATA_PRUNE`). | **GATE 9:** Al solicitar hablar con Cruzmar o cotizar, el bot pausa 24 h, notifica el lead, ignora mensajes automáticos mientras dura la pausa y puede reactivarse limpiamente mediante comando seguro de administrador. | `IN_PROGRESS` |
| **10** | Batería integral de pruebas: seguridad de webhooks (8 casos), conversación comercial (8 escenarios), persistencia SQL, recuperación ante apagón de Docker y auditoría de secretos/logs. | **GATE 10:** 100 % de pruebas funcionales, de seguridad y de recuperación ejecutadas y verificadas con evidencia real. | `LOCKED` |
| **11** | Exportación limpia de los 4 workflows JSON (sin secretos) y redacción final de `docs/` + `README.md` documentando arquitectura, pruebas reales y limitaciones conocidas. | **GATE 11:** Repositorio reproducible, libre de secretos y listo para presentarse como caso de estudio técnico. | `LOCKED` |
