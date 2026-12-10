# Runbook Operativo — WhatsApp AI Agent (Local + Quick Tunnel $0)

Guía práctica del día a día para operar, mantener y diagnosticar el agente de WhatsApp en entorno local (**Windows + Docker Desktop + WSL 2 + Cloudflare Quick Tunnel**) a costo **$0/mes**.

> **Regla de seguridad:** Nunca pegues contraseñas, API keys, tokens ni números personales reales en chats, capturas públicas o commits. Todas las credenciales viven exclusivamente en `.env` (fuera de Git) y en las credenciales cifradas de n8n.

---

## 1. Arranque Diario en 3 Pasos

### Paso 1 — Levantar el stack Docker local
Asegúrate de que **Docker Desktop** esté abierto y ejecuta desde la raíz del repositorio:

```powershell
docker compose up -d
docker compose ps
```

Confirma que ambos contenedores aparezcan en estado `Up`:
- `wa-agent-n8n` (editor local en `http://localhost:5678`)
- `wa-agent-proxy` (Caddy en `http://127.0.0.1:8080`, solo `/webhook/*`)

### Paso 2 — Abrir el Cloudflare Quick Tunnel (`--protocol http2`)
Abre una ventana de PowerShell dedicada (déjala abierta durante toda la sesión) y ejecuta:

```powershell
cloudflared tunnel --protocol http2 --url http://127.0.0.1:8080
```

- **Por qué `--protocol http2`:** evita desconexiones frecuentes de QUIC/UDP en redes residenciales.
- **Por qué `127.0.0.1:8080` y nunca `5678`:** garantiza que todo tráfico externo pase por Caddy (que bloquea `/` y `/rest/*` con `404`) y evita problemas de IPv6 (`::1`) con `localhost` en Windows.
- **Cómo copiar la URL sin cerrar el túnel:** selecciona la URL `https://<subdominio>.trycloudflare.com` con el mouse y haz **clic derecho** (o usa `Ctrl + Shift + C`). **No presiones `Ctrl + C`**, porque eso detiene `cloudflared`.

### Paso 3 — Sincronizar `WEBHOOK_URL` y actualizar Meta for Developers
En una segunda terminal PowerShell dentro del repositorio, ejecuta:

```powershell
.\scripts\update-tunnel-url.ps1 -TunnelUrl "https://<subdominio>.trycloudflare.com"
```

El script automáticamente:
1. Valida estrictamente el formato `^https://[a-z0-9.-]+/?$`.
2. Actualiza únicamente la línea `WEBHOOK_URL=` en `.env`.
3. Recrea `wa-agent-n8n` y espera `HTTP 200` en `http://127.0.0.1:5678/healthz`.
4. Verifica `GET https://<subdominio>.trycloudflare.com/webhook/whatsapp` (esperando **`HTTP 403`** de `01 - Meta Webhook Verification`, prueba de que el tráfico cruza Cloudflare → Caddy → n8n).

Luego, en **Meta for Developers → Tu App → WhatsApp → Configuración → Webhook**:
1. Haz clic en **Editar**.
2. Pega la **Callback URL** exacta impresa por el script (`https://<subdominio>.trycloudflare.com/webhook/whatsapp`).
3. Ingresa tu `META_VERIFY_TOKEN` y pulsa **Verificar y guardar**.

### Apagado limpio al finalizar la sesión
1. En la ventana de `cloudflared`, presiona `Ctrl + C` para cerrar el túnel público.
2. Detén los contenedores para ahorrar RAM/CPU y evitar polling en segundo plano:
   ```powershell
   docker compose stop
   ```

---

## 2. Comandos de Administrador por WhatsApp (`/bot`)

Los comandos `/bot` solo funcionan cuando se envían desde el número exacto configurado en `$env.ADMIN_PHONE_NUMBER` (sin `+`). Si cualquier otro número escribe `/bot ...`, el agente lo ignora como comando y lo atiende como consulta normal sin revelar que existen funciones administrativas.

| Comando | Ejemplo | Qué hace | Consume Gemini |
| :--- | :--- | :--- | :---: |
| `/bot status` | `/bot status` | Muestra conversaciones pausadas activas, pendientes/fallidos en `wa_inbox`, `wa_outbox` y `wa_handover_alerts`, y la versión/fecha CST de la KB `devfolio-core`. | No (`0`) |
| `/bot list-paused` | `/bot list-paused` | Lista hasta 20 conversaciones actualmente en pausa (`bot_paused_until > NOW()`), indicando teléfono, nombre, expiración en CST y motivo del handover. | No (`0`) |
| `/bot resume <telefono>` | `/bot resume 50500000000` | Limpia `bot_paused_until` y `handover_reason` para el número indicado (`8–15` dígitos), reactivando inmediatamente las respuestas automáticas del bot. | No (`0`) |
| `/bot pause <telefono> [horas]` | `/bot pause 50500000000 12` | Pausa manualmente el bot para un número durante `1..168` horas (por defecto `24` horas si se omite `[horas]`). | No (`0`) |
| `/bot help` | `/bot help` | Devuelve el recordatorio corto con la sintaxis válida sin modificar tablas de conversaciones. | No (`0`) |

### Flujo recomendado al recibir un correo formal de Handover en Gmail
1. **Revisa el correo** (`[WhatsApp AI Agent] Solicitud de atención humana — <Contacto>`): incluye datos del contacto, fecha/hora en CST (`America/Managua`), motivo del handover, último mensaje del cliente, respuesta de transición enviada por el bot y los últimos 6 turnos de conversación.
2. **Atiende al cliente personalmente:** durante las siguientes **24 horas**, el asistente automático permanecerá en silencio para ese número (guardando los mensajes entrantes en `wa_messages` sin interrumpirte).
3. **Reactiva el bot al cerrar la atención:** envía desde tu WhatsApp administrador el comando exacto que aparece en el bloque verde al pie del correo:
   ```text
   /bot resume <telefono_del_cliente>
   ```
4. *(Opcional)* Ejecuta `/bot list-paused` para confirmar que no quedan conversaciones en pausa pendientes.

---

## 3. Mantenimiento de la Base de Conocimiento (`devfolio-core`)

La fuente de verdad que consulta el agente vive en [`knowledge/devfolio-core-kb.json`](../knowledge/devfolio-core-kb.json) y se replica en la tabla `wa_knowledge_base` (`key = 'devfolio-core'`) de Supabase.

### Cuándo actualizarla
- Al publicar un nuevo proyecto o caso de estudio en `devfolio-core`.
- Al subir los CVs en PDF (y quitar el aviso de `HTTP 404` de `explicit_boundaries`).
- Al actualizar experiencia laboral, stack tecnológico, enlaces o certificaciones.

### Procedimiento de actualización (2 pasos)
1. Edita [`knowledge/devfolio-core-kb.json`](../knowledge/devfolio-core-kb.json) verificando que toda la información coincida 100 % con lo publicado públicamente en `https://devfolio-core.vercel.app/es` y sin incluir datos privados.
2. Con el stack Docker corriendo (`wa-agent-n8n` en `Up`), sincroniza hacia Supabase:
   ```powershell
   .\scripts\sync-kb.ps1
   ```
3. Verifica la salida limpia del script:
   - `version`: actualiza automáticamente con fecha UTC + prefijo SHA-256 (`YYYY-MM-DD-sha-xxxxxxxx`).
   - `jsonb_bytes` y `updated_at`: confirman persistencia UTF-8 lossless en Supabase.
   - *(Opcional)* Envía `/bot status` desde tu WhatsApp administrador para ver reflejada la nueva versión y hora CST de la KB.

---

## 4. Prevención y Troubleshooting Rápido

### A. Supabase Free Tier se pausa tras 7 días de inactividad
- **Síntoma:** Los nodos Postgres en n8n fallan con `Tenant or user not found`, `Connection terminated` o timeout al volver después de una semana sin uso.
- **Solución:** Ingresa al panel de **Supabase → tu proyecto → Restore project** (toma ~1–2 minutos). Al restaurar, `wa_knowledge_base` y las 6 tablas se conservan intactas.
- **Prevención:** Si vas a realizar una demo, verifica el estado del proyecto en Supabase y corre `/bot status` 5 minutos antes.

### B. Caída o expiración del Quick Tunnel (`Unauthorized: Tunnel not found` / `HTTP 530`)
- **Causa:** Los Quick Tunnels (`*.trycloudflare.com`) son efímeros y pueden rotar si cambia tu red, se suspende la PC o se cierra la ventana de PowerShell.
- **Solución:**
  1. Reinicia `cloudflared tunnel --protocol http2 --url http://127.0.0.1:8080`.
  2. Ejecuta `.\scripts\update-tunnel-url.ps1 -TunnelUrl "https://<nueva-url>.trycloudflare.com"`.
  3. Actualiza la Callback URL en **Meta for Developers → WhatsApp → Configuración**.

### C. Límites diarios gratuitos de Google Gemini (`HTTP 429`)
- **Cuotas actuales:**
  - `gemini-3.5-flash-lite` (modelo principal para texto y visión): **`500` RPD / `15` RPM**.
  - `gemini-3.8-flash` (fallback automático): **`20` RPD / `5` RPM**.
- **Comportamiento del sistema:** si `Call Gemini Primary` recibe `429` o error transitorio, `03 - Inbox Processor` conmuta automáticamente a `Call Gemini Fallback` (`60 s` de timeout). Si ambos fallan, `Handle Item Failure` reprograma `wa_inbox` con backoff exponencial (`30 s`, `60 s`, `120 s`, `240 s`) hasta 5 intentos antes de marcar `failed`.
- **Nota operativa:** los comandos `/bot` y los mensajes recibidos durante pausa de handover consumen **`0` RPD** de Gemini.

### D. Error `131030` de Meta (`Recipient phone number not in allowed list`)
- **Causa:** En **Modo Desarrollo** de Meta, el número de prueba solo puede enviar mensajes hasta a **5 números destinatarios autorizados** manualmente.
- **Solución:** Ve a **Meta for Developers → WhatsApp → API Setup → To (Manage phone number list)** y agrega/verifica el número destinatario con el código OTP de WhatsApp.
- **Si el botón Test de Meta llega a `02` pero los mensajes reales de WhatsApp no entran:** verifica que la WABA esté suscrita a tu app consultando `GET https://graph.facebook.com/v25.0/<WABA_ID>/subscribed_apps` y, si `data` viene vacío, ejecuta `POST https://graph.facebook.com/v25.0/<WABA_ID>/subscribed_apps`.

### E. Rotación de credenciales (sin editar flujos)
| Credencial | Dónde actualizar | Requiere recrear `n8n` |
| :--- | :--- | :---: |
| **System User Token (Meta)** | n8n UI → Credentials → `Meta WhatsApp Cloud API` (sin prefijo `Bearer `) + opcionalmente `.env` | No |
| **Google Gemini API Key** | n8n UI → Credentials → `Google Gemini API` (`x-goog-api-key`) + `.env` (para scripts) | No |
| **Gmail App Password** | n8n UI → Credentials → `Gmail SMTP - Handover Alerts` (`smtp.gmail.com:465`, SSL/TLS) | No |
| **`META_APP_SECRET` / `META_VERIFY_TOKEN`** | `.env` → `docker compose up -d --force-recreate n8n` (y actualizar Verify Token en Meta si cambió) | Sí |
| **`ADMIN_PHONE_NUMBER` / `HANDOVER_ALERT_EMAIL`** | `.env` → `docker compose up -d --force-recreate n8n` | Sí |

### F. Higiene de ejecuciones y espacio en disco
`docker-compose.yml` mantiene activa la poda automática en SQLite:
- `EXECUTIONS_DATA_PRUNE=true`
- `EXECUTIONS_DATA_MAX_AGE=48` (horas)
- `EXECUTIONS_DATA_PRUNE_MAX_COUNT=2000`

Al mantener los 5 workflows con ciclos vacíos de `~185 ms` y detener Docker cuando no esté en uso, el volumen `n8n_data` permanece compacto y sano.

---

## 5. Anexo Breve — Camino Futuro a Operación 24/7

Si en el futuro decides pasar de operación local/demo a disponibilidad continua **24/7**, la arquitectura de los 5 workflows y de Supabase **no requiere reescritura**. Únicamente cambia la capa de borde y la configuración de Meta:

- [ ] **Opción A (URL fija sin VPS):** migrar de Quick Tunnel a **Cloudflare Named Tunnel** con dominio propio (elimina la necesidad de actualizar la Callback URL en Meta).
- [ ] **Opción B (Servidor 24/7):** desplegar los mismos `docker-compose.yml` + `Caddyfile` en un VPS Linux con dominio HTTPS nativo de Caddy (manteniendo el editor de n8n restringido a VPN/SSH tunnel).
- [ ] **Endurecimiento SSL de producción:** cargar el CA Certificate oficial de Supabase en la credencial `Supabase Postgres - WA Agent` (desactivando `Ignore SSL Issues`) y rotar `META_APP_SECRET`.
- [ ] **Meta en Modo Activo (*Live*):** asignar un número/SIM dedicado exclusivo para el bot (nunca migrar tu WhatsApp personal), publicar una página de Política de Privacidad en `devfolio-core` y cambiar la app de Desarrollo a Activo.
