[CmdletBinding()]
param(
    [string]$KbPath = "knowledge/devfolio-core-kb.json",
    [string]$Key = "devfolio-core",
    [string]$Version = ""
)

$ErrorActionPreference = "Stop"

$repoRoot = Split-Path -Parent $PSScriptRoot
$resolvedKbPath = if ([System.IO.Path]::IsPathRooted($KbPath)) {
    $KbPath
} else {
    Join-Path $repoRoot $KbPath
}
$envPath = Join-Path $repoRoot ".env"

if (-not (Test-Path -LiteralPath $resolvedKbPath)) {
    throw "No se encontró el archivo de base de conocimiento: $resolvedKbPath"
}
if (-not (Test-Path -LiteralPath $envPath)) {
    throw "No se encontró .env en la raíz del repositorio: $envPath"
}

# 1. Leer bytes UTF-8 y validar estructura JSON antes de tocar la base de datos
$rawBytes = [System.IO.File]::ReadAllBytes($resolvedKbPath)
if ($rawBytes.Length -eq 0) {
    throw "El archivo JSON está vacío: $resolvedKbPath"
}

$utf8Strict = New-Object System.Text.UTF8Encoding($false, $true)
$jsonText = $utf8Strict.GetString($rawBytes)

try {
    $kbObj = $jsonText | ConvertFrom-Json
} catch {
    throw "JSON inválido en ${resolvedKbPath}: $($_.Exception.Message)"
}

if ([string]::IsNullOrWhiteSpace($kbObj.source_url) -or -not ($kbObj.source_url -match '^https://')) {
    throw "El JSON debe contener un campo 'source_url' válido con https://."
}
if ($null -eq $kbObj.owner) {
    throw "El JSON debe contener el bloque 'owner'."
}
if ($null -eq $kbObj.projects -or $kbObj.projects.Count -lt 1) {
    throw "El JSON debe contener al menos 1 elemento en 'projects'."
}
if ($null -eq $kbObj.sections -or $kbObj.sections.Count -lt 1) {
    throw "El JSON debe contener al menos 1 elemento en 'sections'."
}

# Calcular versión determinística (fecha UTC + prefijo SHA-256) si no se indicó -Version
$sha256 = [System.Security.Cryptography.SHA256]::Create()
try {
    $hashBytes = $sha256.ComputeHash($rawBytes)
    $shortHash = ([System.BitConverter]::ToString($hashBytes) -replace '-', '').ToLowerInvariant().Substring(0, 8)
} finally {
    $sha256.Dispose()
}

$effectiveVersion = if ([string]::IsNullOrWhiteSpace($Version)) {
    "$((Get-Date).ToUniversalTime().ToString('yyyy-MM-dd'))-sha-$shortHash"
} else {
    $Version.Trim()
}

# 2. Cargar credenciales de Postgres desde .env exclusivamente en memoria (sin imprimir secretos)
$envMap = @{}
foreach ($line in [System.IO.File]::ReadAllLines($envPath, [System.Text.Encoding]::UTF8)) {
    if ($line -match '^\s*([A-Za-z_][A-Za-z0-9_]*)=(.*)$') {
        $val = $matches[2].Trim()
        if (($val.StartsWith('"') -and $val.EndsWith('"')) -or ($val.StartsWith("'") -and $val.EndsWith("'"))) {
            $val = $val.Substring(1, $val.Length - 2)
        }
        $envMap[$matches[1]] = $val
    }
}

$requiredVars = @("SUPABASE_DB_HOST", "SUPABASE_DB_PORT", "SUPABASE_DB_NAME", "SUPABASE_DB_USER", "SUPABASE_DB_PASSWORD")
foreach ($varName in $requiredVars) {
    if (-not $envMap.ContainsKey($varName) -or [string]::IsNullOrWhiteSpace($envMap[$varName])) {
        throw "Falta la variable requerida '$varName' en .env."
    }
}

# 3. Verificar que el contenedor n8n esté en ejecución (reutiliza su driver pg sin instalar dependencias locales)
Push-Location $repoRoot
try {
    $runningServices = & docker compose ps --status running --services 2>$null
    if ($LASTEXITCODE -ne 0 -or -not ($runningServices -contains "n8n")) {
        throw "El contenedor 'n8n' no está corriendo. Ejecuta 'docker compose up -d' primero."
    }

    # Transferencia UTF-8 100 % lossless mediante Base64 por stdin
    $b64Payload = [System.Convert]::ToBase64String($rawBytes)

    $nodeScript = @'
const fs = require('fs');
const path = require('path');

let pg;
try {
  pg = require('/usr/local/lib/node_modules/n8n/node_modules/pg');
} catch {
  const base = '/usr/local/lib/node_modules/n8n/node_modules/.pnpm';
  const dir = fs.readdirSync(base).find((d) => d.startsWith('pg@'));
  if (!dir) throw new Error('No se encontró el módulo pg en el contenedor n8n.');
  pg = require(path.join(base, dir, 'node_modules/pg'));
}

(async () => {
  const chunks = [];
  for await (const chunk of process.stdin) chunks.push(chunk);
  const b64 = Buffer.concat(chunks).toString('ascii').trim();
  const rawJson = Buffer.from(b64, 'base64').toString('utf8');
  const parsed = JSON.parse(rawJson);

  const client = new pg.Client({
    host: process.env.PGHOST,
    port: Number(process.env.PGPORT),
    database: process.env.PGDATABASE,
    user: process.env.PGUSER,
    password: process.env.PGPASSWORD,
    ssl: { rejectUnauthorized: false },
  });

  await client.connect();
  try {
    const res = await client.query(
      `INSERT INTO wa_knowledge_base (key, source_url, content, version, updated_at)
       VALUES ($1::text, $2::text, $3::jsonb, $4::text, NOW())
       ON CONFLICT (key) DO UPDATE
       SET
         source_url = EXCLUDED.source_url,
         content = EXCLUDED.content,
         version = EXCLUDED.version,
         updated_at = NOW()
       RETURNING
         key,
         source_url,
         version,
         octet_length(content::text) AS jsonb_bytes,
         updated_at;`,
      [process.env.KB_KEY, String(parsed.source_url), JSON.stringify(parsed), process.env.KB_VERSION]
    );
    console.log(JSON.stringify(res.rows[0]));
  } finally {
    await client.end();
  }
})().catch((err) => {
  console.error(err.message || String(err));
  process.exit(1);
});
'@

    $prevOutputEncoding = $OutputEncoding
    $OutputEncoding = New-Object System.Text.UTF8Encoding($false)
    try {
        $resultRaw = $b64Payload | & docker compose exec -T `
            -e "PGHOST=$($envMap['SUPABASE_DB_HOST'])" `
            -e "PGPORT=$($envMap['SUPABASE_DB_PORT'])" `
            -e "PGDATABASE=$($envMap['SUPABASE_DB_NAME'])" `
            -e "PGUSER=$($envMap['SUPABASE_DB_USER'])" `
            -e "PGPASSWORD=$($envMap['SUPABASE_DB_PASSWORD'])" `
            -e "KB_KEY=$Key" `
            -e "KB_VERSION=$effectiveVersion" `
            n8n node -e $nodeScript
        $exitCode = $LASTEXITCODE
    } finally {
        $OutputEncoding = $prevOutputEncoding
    }

    if ($exitCode -ne 0) {
        throw "Error sincronizando wa_knowledge_base (exit code $exitCode): $resultRaw"
    }

    $row = ($resultRaw | Select-Object -Last 1) | ConvertFrom-Json

    Write-Host "KB sincronizada correctamente en Supabase (wa_knowledge_base):" -ForegroundColor Green
    [PSCustomObject]@{
        key            = $row.key
        source_url     = $row.source_url
        version        = $row.version
        file_bytes     = $rawBytes.Length
        jsonb_bytes    = $row.jsonb_bytes
        sections_count = $kbObj.sections.Count
        projects_count = $kbObj.projects.Count
        updated_at     = $row.updated_at
    } | Format-List
} finally {
    Pop-Location
}
