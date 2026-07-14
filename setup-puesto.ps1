<#
.SYNOPSIS
  Instala Portal Code en un puesto nuevo desde GitHub Releases.

.DESCRIPTION
  Descarga el último .vsix estable del repo privado de PortalUP Stack y lo
  instala en VS Code. Opcionalmente configura el token de GitHub para
  actualizaciones automáticas y la conexión LLM.

  Para puestos de DESARROLLO: usar -DevMode para además clonar el repo e
  instalar dependencias de Node.

.PARAMETER DevMode
  Clona el repo de código y hace npm install (para desarrolladores).

.PARAMETER Channel
  Canal de release: "stable" (default) o "qa" (pre-releases).

.PARAMETER Token
  Token de GitHub explicito (fine-grained, contents:read). Se usa al vuelo y NO se
  persiste. Sin este parametro el script resuelve el token solo (config del puesto,
  variables de entorno, gh CLI, credenciales git) y solo pregunta como ultimo recurso.

.EXAMPLE
  .\setup-puesto.ps1
  .\setup-puesto.ps1 -DevMode
  .\setup-puesto.ps1 -Channel qa
  .\setup-puesto.ps1 -Token github_pat_xxx
#>
param(
  [switch]$DevMode,
  [ValidateSet("stable","qa")]
  [string]$Channel = "stable",
  [string]$Token = ""
)

$ErrorActionPreference = "Stop"
$SetupVersion = "2026-07-14"
$Repo = "fdirico/PortalupStack"
$Home2 = if ($env:PORTALUP_HOME) { $env:PORTALUP_HOME } else { Join-Path $env:USERPROFILE ".portalup" }

# Escribe texto como UTF-8 SIN BOM. En PowerShell 5.1 `Set-Content -Encoding UTF8`
# agrega BOM, y JSON.parse (Node/plugin) rechaza un JSON con BOM: el config quedaba
# ilegible para Portal Code y sus escritores lo reescribian desde cero (perdiendo
# bloques como updates.token). Fuente unica de escritura del config en este script.
function Write-Utf8NoBom {
  param([string]$FilePath, [string]$Content)
  [System.IO.File]::WriteAllText($FilePath, $Content, (New-Object System.Text.UTF8Encoding($false)))
}

# Merge no destructivo sobre el config.json del puesto: agrega/actualiza SOLO las
# propiedades indicadas de un bloque, preservando todo lo demas. Si el archivo existe
# pero no parsea, NO se toca (jamas se reescribe un config ilegible desde cero).
function Set-PortalConfigValues {
  param([string]$BlockName, [hashtable]$Values)
  if (-not (Test-Path $Home2)) { New-Item -ItemType Directory -Force -Path $Home2 | Out-Null }
  $ConfigPath = Join-Path $Home2 "config.json"
  $Config = $null
  if (Test-Path $ConfigPath) {
    try { $Config = Get-Content $ConfigPath -Raw | ConvertFrom-Json } catch { $Config = $null }
    if ($null -eq $Config) {
      Write-Host "  [AVISO] $ConfigPath existe pero no se pudo leer como JSON." -ForegroundColor Yellow
      Write-Host "  NO se modifica para no perder tu configuracion. Agrega a mano el bloque '$BlockName'." -ForegroundColor Yellow
      return $false
    }
  }
  if ($null -eq $Config) { $Config = New-Object PSObject }
  if (-not ($Config.PSObject.Properties.Name -contains $BlockName) -or $null -eq $Config.$BlockName) {
    $Config | Add-Member -Force -NotePropertyName $BlockName -NotePropertyValue (New-Object PSObject)
  }
  foreach ($key in $Values.Keys) {
    $Config.$BlockName | Add-Member -Force -NotePropertyName $key -NotePropertyValue $Values[$key]
  }
  Write-Utf8NoBom -FilePath $ConfigPath -Content ($Config | ConvertTo-Json -Depth 10)
  return $true
}

# Descarga un asset de GitHub Releases. Para repos PRIVADOS hay que usar la
# URL de API del asset con Accept: application/octet-stream (la
# browser_download_url da 404 aunque se envie el token). GitHub responde 302
# hacia una URL firmada de storage: alli NO se debe reenviar el Authorization
# (el storage rechaza dos mecanismos de auth), por eso el redirect se sigue
# a mano sin el header.
function Get-ReleaseAsset {
  param([string]$AssetApiUrl, [string]$OutFile, [string]$AuthToken)
  # PS 5.1: Invoke-WebRequest con -MaximumRedirection 0 lanza una excepcion
  # SIN respuesta utilizable, asi que el 302 se captura con HttpWebRequest
  # (AllowAutoRedirect=false) y la URL firmada de storage se descarga aparte,
  # SIN Authorization (el storage rechaza dos mecanismos de auth).
  $req = [System.Net.WebRequest]::CreateHttp($AssetApiUrl)
  $req.Method = "GET"
  $req.Accept = "application/octet-stream"
  $req.UserAgent = "portal-code-installer"
  $req.AllowAutoRedirect = $false
  if ($AuthToken) { $req.Headers["Authorization"] = "Bearer $AuthToken" }
  try {
    $resp = $req.GetResponse()
  } catch [System.Net.WebException] {
    if ($_.Exception.Response) { $resp = $_.Exception.Response } else { throw }
  }
  $status = [int]$resp.StatusCode
  if ($status -ge 300 -and $status -lt 400) {
    $loc = $resp.Headers["Location"]
    $resp.Close()
    if (-not $loc) { throw "Redirect sin Location al descargar $AssetApiUrl" }
    Invoke-WebRequest -Uri $loc -OutFile $OutFile -Headers @{ "User-Agent" = "portal-code-installer" }
  } elseif ($status -ge 200 -and $status -lt 300) {
    $fs = [System.IO.File]::Create($OutFile)
    try { $resp.GetResponseStream().CopyTo($fs) } finally { $fs.Close(); $resp.Close() }
  } else {
    $resp.Close()
    throw "HTTP $status al descargar $AssetApiUrl (token invalido o sin permisos?)"
  }
}

Write-Host "`n=== Portal Code - Instalacion de puesto (setup $SetupVersion) ===" -ForegroundColor Cyan

# 1. Verificar VS Code
$codeCmd = Get-Command code -ErrorAction SilentlyContinue
if (-not $codeCmd) {
  Write-Host "[ERROR] VS Code ('code') no esta en PATH." -ForegroundColor Red
  Write-Host "  Abre VS Code > Ctrl+Shift+P > 'Shell Command: Install' o agrega Code al PATH." -ForegroundColor Yellow
  exit 1
}

# 2. Token de GitHub (necesario para repo privado) - CASCADA sin preguntar:
#    -Token > config (updates.token) > env GITHUB_TOKEN/GH_TOKEN > gh CLI >
#    credenciales git > prompt (ultimo recurso). Solo el token pegado a mano se
#    persiste; los demas se re-resuelven solos en cada corrida (y no se copia una
#    credencial de alcance amplio a texto plano).
$TokenPath = Join-Path $Home2 "config.json"
$TokenSource = ""
if ($Token) { $TokenSource = "parametro -Token" }

if (-not $Token -and (Test-Path $TokenPath)) {
  try {
    $cfg = Get-Content $TokenPath -Raw | ConvertFrom-Json
    if ($cfg.updates -and $cfg.updates.token) { $Token = $cfg.updates.token; $TokenSource = "config del puesto (updates.token)" }
    if ($cfg.connection -and $cfg.connection.apiKey) { Write-Host "[OK] Config existente detectada (engine: $($cfg.connection.mode))." -ForegroundColor Green }
  } catch {}
}

if (-not $Token -and $env:GITHUB_TOKEN) { $Token = $env:GITHUB_TOKEN.Trim(); $TokenSource = "variable de entorno GITHUB_TOKEN" }
if (-not $Token -and $env:GH_TOKEN) { $Token = $env:GH_TOKEN.Trim(); $TokenSource = "variable de entorno GH_TOKEN" }

if (-not $Token) {
  $ghCmd = Get-Command gh -ErrorAction SilentlyContinue
  if ($ghCmd) {
    try {
      $ghToken = (& gh auth token 2>$null)
      if ($LASTEXITCODE -eq 0 -and $ghToken) { $Token = "$ghToken".Trim(); $TokenSource = "gh CLI (gh auth token)" }
    } catch {}
  }
}

if (-not $Token) {
  $gitCmd = Get-Command git -ErrorAction SilentlyContinue
  if ($gitCmd) {
    try {
      # credential.interactive=false + GIT_TERMINAL_PROMPT=0: consulta el credential
      # manager SIN abrir prompts; si no hay credencial guardada, sigue de largo.
      # PS 5.1: pipear strings al stdin de git NO es confiable (git no ve las lineas
      # y falla con "missing protocol field") -> archivo temporal + redireccion cmd.
      # El archivo solo contiene protocol/host, ningun secreto.
      $credIn = Join-Path $env:TEMP "portal-cred-in.txt"
      [System.IO.File]::WriteAllText($credIn, "protocol=https`nhost=github.com`n`n", (New-Object System.Text.UTF8Encoding($false)))
      $prevPrompt = $env:GIT_TERMINAL_PROMPT
      $env:GIT_TERMINAL_PROMPT = "0"
      $credOutput = cmd /c "git -c credential.interactive=false credential fill < `"$credIn`" 2>nul"
      $env:GIT_TERMINAL_PROMPT = $prevPrompt
      Remove-Item $credIn -Force -ErrorAction SilentlyContinue
      $credLine = $credOutput | Where-Object { $_ -like "password=*" } | Select-Object -First 1
      if ($credLine) {
        $credToken = "$credLine".Substring("password=".Length).Trim()
        if ($credToken) { $Token = $credToken; $TokenSource = "credenciales git (credential manager)" }
      }
    } catch {}
  }
}

$TokenPrompted = $false
if (-not $Token) {
  Write-Host "`n[ATENCION] El repo de PortalUP Stack es privado." -ForegroundColor Yellow
  Write-Host "  Necesitas un token de GitHub (fine-grained, contents:read)." -ForegroundColor Yellow
  Write-Host "  Crealo en: https://github.com/settings/personal-access-tokens/new" -ForegroundColor Yellow
  Write-Host "  Permisos: Repository access > fdirico/PortalupStack > Contents: Read-only" -ForegroundColor Yellow
  Write-Host "  (Se guardara en $TokenPath - no se vuelve a pedir en proximas corridas.)" -ForegroundColor Yellow
  $Token = Read-Host "  Pega tu token (o Enter para saltar - usara el .vsix que encuentres manualmente)"
  if ($Token) { $Token = $Token.Trim(); $TokenSource = "ingresado manualmente"; $TokenPrompted = $true }
} else {
  Write-Host "[OK] Token de GitHub resuelto via: $TokenSource" -ForegroundColor Green
}

# 3. Descargar el ultimo .vsix
$ApiUrl = "https://api.github.com/repos/$Repo/releases?per_page=20"
$Headers = @{ "Accept" = "application/vnd.github+json"; "User-Agent" = "portal-code-installer" }
if ($Token) { $Headers["Authorization"] = "Bearer $Token" }

Write-Host "`n[1/4] Buscando ultima version ($Channel)..." -ForegroundColor Cyan
try {
  $Releases = Invoke-RestMethod -Uri $ApiUrl -Headers $Headers -ErrorAction Stop
} catch {
  $Status = $_.Exception.Response.StatusCode.value__
  if ($Status -eq 404) {
    Write-Host "[ERROR] Repo no encontrado. Verifica tu token de GitHub." -ForegroundColor Red
  } else {
    Write-Host "[ERROR] No se pudo conectar a GitHub: $_" -ForegroundColor Red
  }
  exit 1
}

# Filtrar por canal y encontrar el ultimo con .vsix
if ($Channel -eq "stable") {
  $Filtered = $Releases | Where-Object { -not $_.prerelease }
} else {
  $Filtered = $Releases
}
$Latest = $Filtered | Where-Object { $_.assets | Where-Object { $_.name -like "*.vsix" } } | Select-Object -First 1

if (-not $Latest) {
  Write-Host "[ERROR] No hay releases con .vsix en el canal $Channel." -ForegroundColor Red
  exit 1
}

$VsixAsset = $Latest.assets | Where-Object { $_.name -like "*.vsix" } | Select-Object -First 1
$Version = $Latest.tag_name
Write-Host "  Encontrada: $Version" -ForegroundColor Green

# 4. Descargar
$TmpDir = Join-Path $env:TEMP "portal-code-install"
New-Item -ItemType Directory -Force -Path $TmpDir | Out-Null
$VsixPath = Join-Path $TmpDir $VsixAsset.name

Write-Host "[2/4] Descargando $($VsixAsset.name)..." -ForegroundColor Cyan
Get-ReleaseAsset -AssetApiUrl $VsixAsset.url -OutFile $VsixPath -AuthToken $Token

# Verificar SHA256 si existe
$ShaAsset = $Latest.assets | Where-Object { $_.name -like "*.sha256" } | Select-Object -First 1
if ($ShaAsset) {
  $ShaPath = Join-Path $TmpDir $ShaAsset.name
  Get-ReleaseAsset -AssetApiUrl $ShaAsset.url -OutFile $ShaPath -AuthToken $Token
  $Expected = (Get-Content $ShaPath -Raw).Trim().Split()[0]
  $Actual = (Get-FileHash $VsixPath -Algorithm SHA256).Hash.ToLower()
  if ($Expected -ne $Actual) {
    Write-Host "[ERROR] Checksum SHA256 no coincide. Descarga corrupta." -ForegroundColor Red
    exit 1
  }
  Write-Host "  Checksum SHA256 verificado." -ForegroundColor Green
}

# 5. Instalar
Write-Host "[3/4] Instalando en VS Code..." -ForegroundColor Cyan
& code --install-extension $VsixPath --force
Write-Host "  Instalado." -ForegroundColor Green

# 6. Persistir configuracion (merge no destructivo, UTF-8 sin BOM):
#    - el token SOLO si fue pegado a mano (los de env/gh/git se re-resuelven solos)
#    - el canal SOLO si vino explicito en -Channel
$UpdatesToSave = @{}
if ($TokenPrompted -and $Token) { $UpdatesToSave["token"] = $Token }
if ($PSBoundParameters.ContainsKey("Channel")) { $UpdatesToSave["channel"] = $Channel }
if ($UpdatesToSave.Count -gt 0) {
  Write-Host "[4/4] Guardando configuracion..." -ForegroundColor Cyan
  if (Set-PortalConfigValues -BlockName "updates" -Values $UpdatesToSave) {
    Write-Host "  Guardado en $TokenPath ($($UpdatesToSave.Keys -join ', '))" -ForegroundColor Green
  }
}

# Cleanup
Remove-Item -Recurse -Force $TmpDir -ErrorAction SilentlyContinue

Write-Host "`n=== Portal Code $Version instalado ===" -ForegroundColor Green
Write-Host "  Abre VS Code y ejecuta Reload Window para activar la extension." -ForegroundColor Yellow

# DevMode: obtener o actualizar el repo de codigo. CON MEMORIA: el directorio se
# pregunta solo la primera vez y queda persistido en config (dev.repoDir); las
# corridas siguientes hacen git pull en vez de clonar.
if ($DevMode) {
  $CloneDir = ""
  if (Test-Path $TokenPath) {
    try {
      $cfgDev = Get-Content $TokenPath -Raw | ConvertFrom-Json
      if ($cfgDev.dev -and $cfgDev.dev.repoDir) { $CloneDir = $cfgDev.dev.repoDir }
    } catch {}
  }
  if (-not $CloneDir) {
    $CloneDir = Read-Host "`n  Directorio para el repo de codigo (Enter para saltar)"
    if ($CloneDir) { Set-PortalConfigValues -BlockName "dev" -Values @{ repoDir = $CloneDir } | Out-Null }
  }
  if ($CloneDir) {
    if (Test-Path (Join-Path $CloneDir ".git")) {
      Write-Host "`n[DEV] Repo existente en $CloneDir - actualizando (git pull)..." -ForegroundColor Cyan
      Push-Location $CloneDir
      git pull
    } else {
      Write-Host "`n[DEV] Clonando repo en $CloneDir..." -ForegroundColor Cyan
      $ghCmd = Get-Command gh -ErrorAction SilentlyContinue
      if ($ghCmd) {
        & gh repo clone $Repo $CloneDir
      } elseif ($Token) {
        # Header de un solo uso: el token NO queda persistido en la URL del remote.
        git -c "http.extraHeader=Authorization: Bearer $Token" clone "https://github.com/$Repo.git" $CloneDir
      } else {
        git clone "https://github.com/$Repo.git" $CloneDir
      }
      if (-not (Test-Path (Join-Path $CloneDir ".git"))) {
        Write-Host "  [ERROR] El clone no se completo." -ForegroundColor Red
        exit 1
      }
      Push-Location $CloneDir
    }
    npm install
    Push-Location vscode-pstack
    npm install
    Pop-Location
    Pop-Location
    Write-Host "  Repo de codigo listo en $CloneDir" -ForegroundColor Green
    Write-Host "  Abre VS Code > File > Open Folder > $CloneDir" -ForegroundColor Yellow
  }
}

Write-Host "`nPara configurar el motor LLM:" -ForegroundColor Cyan
Write-Host "  1. Abre el chat de Portal Code" -ForegroundColor White
Write-Host "  2. Click en el engranaje (icono de configuracion)" -ForegroundColor White
Write-Host "  3. 'Configurar modelo LLM'" -ForegroundColor White
Write-Host ""
