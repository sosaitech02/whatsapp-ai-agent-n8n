[CmdletBinding()]
param(
    [Parameter(Mandatory = $true)]
    [string]$TunnelUrl
)

$ErrorActionPreference = "Stop"

# 1. Validación estricta del parámetro (solo https://hostname opcionalmente terminado en /)
if ($TunnelUrl -notmatch '^https://[a-z0-9.-]+/?$') {
    throw "URL de túnel inválida: '$TunnelUrl'. Debe cumplir el formato estricto '^https://[a-z0-9.-]+/?$' (sin espacios, rutas ni parámetros)."
}

$baseUrl = $TunnelUrl.TrimEnd('/').ToLowerInvariant()
$uri = [System.Uri]$baseUrl
$hostName = $uri.Host

if ([string]::IsNullOrWhiteSpace($hostName) -or -not $hostName.Contains('.') -or $hostName.Contains('..') -or $hostName.StartsWith('.') -or $hostName.EndsWith('.') -or $hostName.StartsWith('-') -or $hostName.EndsWith('-')) {
    throw "Hostname inválido en TunnelUrl: '$hostName'."
}

$webhookUrl = "$baseUrl/"
$callbackUrl = "$baseUrl/webhook/whatsapp"

$repoRoot = Split-Path -Parent $PSScriptRoot
$envPath = Join-Path $repoRoot ".env"

if (-not (Test-Path -LiteralPath $envPath)) {
    throw "No se encontró el archivo .env en la raíz del repositorio: $envPath"
}

# 2. Actualizar ÚNICAMENTE la línea WEBHOOK_URL= en .env (sin modificar ni imprimir otras variables)
$utf8NoBom = New-Object System.Text.UTF8Encoding($false)
$rawContent = [System.IO.File]::ReadAllText($envPath, $utf8NoBom)
$lineBreak = if ($rawContent.Contains("`r`n")) { "`r`n" } else { "`n" }
$hasTrailingNewline = $rawContent.EndsWith("`n")
$lines = $rawContent -split "\r?\n"
if ($hasTrailingNewline -and $lines.Length -gt 0 -and $lines[$lines.Length - 1] -eq "") {
    $lines = $lines[0..($lines.Length - 2)]
}

$updatedCount = 0
for ($i = 0; $i -lt $lines.Length; $i++) {
    if ($lines[$i] -match '^\s*WEBHOOK_URL=') {
        $lines[$i] = "WEBHOOK_URL=$webhookUrl"
        $updatedCount++
    }
}

if ($updatedCount -ne 1) {
    throw "Se esperaba exactamente 1 línea 'WEBHOOK_URL=' en .env, pero se encontraron $updatedCount. Operación abortada sin modificar .env."
}

$newContent = ($lines -join $lineBreak) + $(if ($hasTrailingNewline) { $lineBreak } else { "" })
[System.IO.File]::WriteAllText($envPath, $newContent, $utf8NoBom)

# 3. Recrear contenedor n8n y esperar salud en http://127.0.0.1:5678/healthz
Push-Location $repoRoot
try {
    Write-Host "Recreando contenedor n8n con nueva WEBHOOK_URL..." -ForegroundColor Cyan
    & docker compose up -d --force-recreate n8n
    if ($LASTEXITCODE -ne 0) {
        throw "Error ejecutando 'docker compose up -d --force-recreate n8n' (exit code $LASTEXITCODE)."
    }

    $healthy = $false
    for ($attempt = 1; $attempt -le 30; $attempt++) {
        $healthCode = & curl.exe -sS -o NUL -w "%{http_code}" "http://127.0.0.1:5678/healthz" 2>$null
        if ($LASTEXITCODE -eq 0 -and $healthCode -eq "200") {
            $healthy = $true
            break
        }
        Start-Sleep -Seconds 2
    }

    if (-not $healthy) {
        throw "El contenedor n8n no respondió HTTP 200 en http://127.0.0.1:5678/healthz tras 60 segundos."
    }

    $containerWebhookUrl = (& docker compose exec -T n8n printenv WEBHOOK_URL 2>$null | Out-String).Trim()

    # 4. Probar GET <CallbackUrl> (esperado HTTP 403 de 01 - Meta Webhook Verification sin verify token)
    $probeStatus = & curl.exe -sS -m 15 -o NUL -w "%{http_code}" "$callbackUrl" 2>$null
    $probeExit = $LASTEXITCODE
    $dnsFallbackUsed = $false

    if ($probeExit -eq 6 -or [string]::IsNullOrWhiteSpace($probeStatus) -or $probeStatus -eq "000") {
        # Fallback DNS vía 1.1.1.1 si el DNS local aún no propaga el nuevo subdominio trycloudflare.com
        try {
            $dnsRec = Resolve-DnsName -Name $hostName -Type A -Server "1.1.1.1" -ErrorAction Stop | Where-Object { $_.QueryType -eq "A" } | Select-Object -First 1
            if ($dnsRec -and $dnsRec.IPAddress) {
                $probeStatus = & curl.exe -sS -m 15 --resolve "${hostName}:443:$($dnsRec.IPAddress)" -o NUL -w "%{http_code}" "$callbackUrl" 2>$null
                $dnsFallbackUsed = $true
            }
        } catch {
            # Mantener $probeStatus previo si falla 1.1.1.1
        }
    }

    $probeOk = ($probeStatus -eq "403")
    Write-Host ""
    Write-Host "=== Quick Tunnel actualizado correctamente ===" -ForegroundColor Green
    [PSCustomObject]@{
        WEBHOOK_URL_in_n8n = $containerWebhookUrl
        Meta_Callback_URL  = $callbackUrl
        Healthz_Status     = "200 OK"
        Webhook_GET_Status = $probeStatus
        Webhook_Verified   = $probeOk
        DNS_1_1_1_1_Used   = $dnsFallbackUsed
    } | Format-List

    if (-not $probeOk) {
        Write-Warning "GET $callbackUrl devolvió HTTP $probeStatus (se esperaba 403 de 01 - Meta Webhook Verification). Verifica que cloudflared esté corriendo y que el workflow 01 esté activo."
    }

    Write-Host "Siguiente paso en Meta for Developers:" -ForegroundColor Yellow
    Write-Host "  1. Pega esta Callback URL exacta: $callbackUrl"
    Write-Host "  2. Ingresa tu META_VERIFY_TOKEN y pulsa 'Verificar y guardar'."
    Write-Host ""
    Write-Host "Recordatorio diario de túnel (usar siempre HTTP/2):" -ForegroundColor Cyan
    Write-Host "  cloudflared tunnel --protocol http2 --url http://127.0.0.1:8080"
} finally {
    Pop-Location
}
