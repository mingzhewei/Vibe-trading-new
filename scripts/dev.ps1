param(
  [string]$Command = "help",
  [string]$Service = "all"
)

$ErrorActionPreference = "Stop"

$ScriptDir = Split-Path -Parent $MyInvocation.MyCommand.Path
$Root = Resolve-Path (Join-Path $ScriptDir "..")
$Root = $Root.Path
$StateDir = if ($env:VIBE_DEV_STATE_DIR) { $env:VIBE_DEV_STATE_DIR } else { Join-Path $Root ".vibe-dev" }
$LogDir = Join-Path $StateDir "logs"
$PidDir = Join-Path $StateDir "pids"

$BackendHost = if ($env:VIBE_BACKEND_HOST) { $env:VIBE_BACKEND_HOST } else { "127.0.0.1" }
$BackendPort = if ($env:VIBE_BACKEND_PORT) { [int]$env:VIBE_BACKEND_PORT } else { 8899 }
$FrontendHost = if ($env:VIBE_FRONTEND_HOST) { $env:VIBE_FRONTEND_HOST } else { "127.0.0.1" }
$FrontendPort = if ($env:VIBE_FRONTEND_PORT) { [int]$env:VIBE_FRONTEND_PORT } else { 5899 }

New-Item -ItemType Directory -Force -Path $LogDir, $PidDir | Out-Null

function Show-Usage {
  @"
Usage: scripts\dev.ps1 <command>

Commands:
  up                 Start backend and frontend dev servers
  stop               Stop dev servers started by this script
  restart [service]  Restart backend, frontend, or all services
  status             Show process status and URLs
  logs [service]     Tail logs for backend, frontend, or all
  open               Open the frontend in the default browser
  urls               Print local dev URLs

Environment:
  VIBE_BACKEND_PORT   Backend port (default: 8899)
  VIBE_FRONTEND_PORT  Frontend port (default: 5899)
  PYTHON              Python binary (default: local .venv, agent .venv, parent .venv, then python)
"@
}

function Get-PidFile([string]$Name) {
  Join-Path $PidDir "$Name.pid"
}

function Get-LogPaths([string]$Name) {
  if ($Name -eq "all") {
    return @(
      (Join-Path $LogDir "backend.log"),
      (Join-Path $LogDir "backend.err.log"),
      (Join-Path $LogDir "frontend.log"),
      (Join-Path $LogDir "frontend.err.log")
    )
  }
  return @(
    (Join-Path $LogDir "$Name.log"),
    (Join-Path $LogDir "$Name.err.log")
  )
}

function Get-PythonBin {
  if ($env:PYTHON) {
    return $env:PYTHON
  }

  $Parent = Split-Path -Parent $Root
  $Candidates = @(
    (Join-Path $Root ".venv\Scripts\python.exe"),
    (Join-Path $Root "agent\.venv\Scripts\python.exe"),
    (Join-Path $Parent ".venv\Scripts\python.exe"),
    (Join-Path $Root ".venv\bin\python"),
    (Join-Path $Root "agent\.venv\bin\python"),
    (Join-Path $Parent ".venv\bin\python")
  )
  foreach ($Candidate in $Candidates) {
    if (Test-Path $Candidate) {
      return (Resolve-Path $Candidate).Path
    }
  }

  $PythonCommand = Get-Command python -ErrorAction SilentlyContinue
  if ($PythonCommand) {
    return $PythonCommand.Source
  }
  throw "Python not found. Set PYTHON to the project virtualenv python."
}

function Get-ServiceUrl([string]$Name) {
  switch ($Name) {
    "backend" { return "http://127.0.0.1:$BackendPort/health" }
    "frontend" { return "http://127.0.0.1:$FrontendPort" }
    default { throw "unknown service: $Name" }
  }
}

function Test-Url([string]$Url) {
  try {
    Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 $Url | Out-Null
    return $true
  } catch {
    return $false
  }
}

function Test-Running([string]$Name) {
  $PidFile = Get-PidFile $Name
  if (-not (Test-Path $PidFile)) {
    return $false
  }
  $RawPid = (Get-Content $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1)
  if (-not $RawPid) {
    return $false
  }
  $Process = Get-Process -Id ([int]$RawPid) -ErrorAction SilentlyContinue
  return $null -ne $Process
}

function Get-ServicePort([string]$Name) {
  switch ($Name) {
    "backend" { return $BackendPort }
    "frontend" { return $FrontendPort }
    default { throw "unknown service: $Name" }
  }
}

function Get-PortOwners([int]$Port) {
  $Owners = @()
  try {
    $Owners += Get-NetTCPConnection -LocalPort $Port -ErrorAction Stop |
      Where-Object { $_.State -eq "Listen" } |
      Select-Object -ExpandProperty OwningProcess
  } catch {
    $Owners = @()
  }

  if (-not $Owners) {
    $Lines = & netstat -ano -p tcp 2>$null
    foreach ($Line in $Lines) {
      $Parts = $Line -split "\s+" | Where-Object { $_ }
      if ($Parts.Count -ge 5 -and $Parts[0] -eq "TCP" -and $Parts[1] -match "[:.]$Port$" -and $Parts[3] -eq "LISTENING") {
        $Owners += [int]$Parts[4]
      }
    }
  }

  return $Owners | Where-Object { $_ -and $_ -ne 0 } | Select-Object -Unique
}

function Stop-ProcessIfExists([int]$ProcessId) {
  $Process = Get-Process -Id $ProcessId -ErrorAction SilentlyContinue
  if ($Process) {
    Stop-Process -Id $ProcessId -Force -ErrorAction SilentlyContinue
    Start-Sleep -Milliseconds 200
    if (Get-Process -Id $ProcessId -ErrorAction SilentlyContinue) {
      & taskkill.exe /F /PID $ProcessId | Out-Null
    }
  }
}

function Start-ServiceProcess(
  [string]$Name,
  [string]$FilePath,
  [string[]]$ArgumentList,
  [string]$WorkingDirectory
) {
  if (Test-Running $Name) {
    $ExistingPid = Get-Content (Get-PidFile $Name)
    Write-Output "$Name already running (pid $ExistingPid)"
    return
  }

  Write-Output "starting $Name..."
  $Stdout = (Get-LogPaths $Name)[0]
  $Stderr = (Get-LogPaths $Name)[1]
  $Process = Start-Process `
    -FilePath $FilePath `
    -ArgumentList $ArgumentList `
    -WorkingDirectory $WorkingDirectory `
    -RedirectStandardOutput $Stdout `
    -RedirectStandardError $Stderr `
    -WindowStyle Hidden `
    -PassThru
  Set-Content -Path (Get-PidFile $Name) -Value $Process.Id
  Write-Output "$Name pid $($Process.Id), log $Stdout, err $Stderr"
}

function Stop-ServiceProcess([string]$Name) {
  $PidFile = Get-PidFile $Name
  if (-not (Test-Path $PidFile)) {
    Write-Output "$Name not started by scripts/dev.ps1"
    return
  }

  $RawPid = Get-Content $PidFile -ErrorAction SilentlyContinue | Select-Object -First 1
  $Stopped = $false
  if ($RawPid) {
    $Process = Get-Process -Id ([int]$RawPid) -ErrorAction SilentlyContinue
    if ($Process) {
      Write-Output "stopping $Name (pid $RawPid)..."
      Stop-ProcessIfExists ([int]$RawPid)
      $Stopped = $true
    }
  }

  $Port = Get-ServicePort $Name
  $Owners = Get-PortOwners $Port
  foreach ($Owner in $Owners) {
    if ($Owner -and ($Owner -ne 0) -and ($Owner -ne [int]$PID)) {
      Write-Output "stopping $Name listener (pid $Owner)..."
      Stop-ProcessIfExists ([int]$Owner)
      $Stopped = $true
    }
  }

  if (-not $Stopped) {
    Write-Output "$Name not running"
  }
  Remove-Item -Force $PidFile -ErrorAction SilentlyContinue
}

function Wait-ForUrl([string]$Name, [string]$Url, [int]$Attempts = 30) {
  Write-Output "waiting for $Name at $Url"
  for ($I = 1; $I -le $Attempts; $I++) {
    if (Test-Url $Url) {
      Write-Output "$Name ready"
      return
    }
    if (-not (Test-Running $Name)) {
      throw "$Name exited early; see $((Get-LogPaths $Name) -join ', ')"
    }
    Start-Sleep -Seconds 1
  }
  throw "$Name not ready after ${Attempts}s; see $((Get-LogPaths $Name) -join ', ')"
}

function Start-Backend {
  $Url = Get-ServiceUrl "backend"
  if ((-not (Test-Running "backend")) -and (Test-Url $Url)) {
    $Owners = Get-PortOwners $BackendPort
    if ($Owners) {
      Set-Content -Path (Get-PidFile "backend") -Value ($Owners[0])
      Write-Output "backend already reachable at $Url (adopted pid $($Owners[0]))"
    } else {
      Remove-Item -Force (Get-PidFile "backend") -ErrorAction SilentlyContinue
      Write-Output "backend already reachable at $Url (external)"
    }
    return
  }

  $PythonBin = Get-PythonBin
  $OldPythonPath = $env:PYTHONPATH
  try {
    $AgentPath = Join-Path $Root "agent"
    $env:PYTHONPATH = if ($OldPythonPath) { "$AgentPath;$OldPythonPath" } else { $AgentPath }
    Start-ServiceProcess "backend" $PythonBin @(
      "-m", "cli", "serve",
      "--host", $BackendHost,
      "--port", "$BackendPort"
    ) $Root
  } finally {
    $env:PYTHONPATH = $OldPythonPath
  }
}

function Start-Frontend {
  $Url = Get-ServiceUrl "frontend"
  if ((-not (Test-Running "frontend")) -and (Test-Url $Url)) {
    $Owners = Get-PortOwners $FrontendPort
    if ($Owners) {
      Set-Content -Path (Get-PidFile "frontend") -Value ($Owners[0])
      Write-Output "frontend already reachable at $Url (adopted pid $($Owners[0]))"
    } else {
      Remove-Item -Force (Get-PidFile "frontend") -ErrorAction SilentlyContinue
      Write-Output "frontend already reachable at $Url (external)"
    }
    return
  }

  $FrontendDir = Join-Path $Root "frontend"
  if (-not (Test-Path (Join-Path $FrontendDir "node_modules"))) {
    Write-Output "frontend node_modules missing; running npm install..."
    Push-Location $FrontendDir
    try {
      & npm.cmd install
      if ($LASTEXITCODE -ne 0) {
        throw "npm install failed with exit code $LASTEXITCODE"
      }
    } finally {
      Pop-Location
    }
  }

  $Node = Get-Command node -ErrorAction SilentlyContinue
  if (-not $Node) {
    throw "node not found on PATH"
  }
  $ViteJs = Join-Path $FrontendDir "node_modules\vite\bin\vite.js"
  if (-not (Test-Path $ViteJs)) {
    throw "Vite entry not found at $ViteJs. Run npm install in frontend."
  }

  $OldApiUrl = $env:VITE_API_URL
  try {
    if (-not $env:VITE_API_URL) {
      $env:VITE_API_URL = "http://127.0.0.1:$BackendPort"
    }
    Start-ServiceProcess "frontend" $Node.Source @(
      $ViteJs,
      "--host", $FrontendHost,
      "--port", "$FrontendPort"
    ) $FrontendDir
  } finally {
    $env:VITE_API_URL = $OldApiUrl
  }
}

function Start-All {
  Start-Backend
  Start-Frontend
  try {
    Wait-ForUrl "backend" (Get-ServiceUrl "backend") 30
    Wait-ForUrl "frontend" (Get-ServiceUrl "frontend") 30
  } catch {
    Stop-All
    throw
  }
  Show-Urls
}

function Stop-All {
  Stop-ServiceProcess "frontend"
  Stop-ServiceProcess "backend"
}

function Restart-Services([string]$Target) {
  switch ($Target) {
    "backend" {
      Stop-ServiceProcess "backend"
      Start-Backend
      Wait-ForUrl "backend" (Get-ServiceUrl "backend") 30
    }
    "frontend" {
      Stop-ServiceProcess "frontend"
      Start-Frontend
      Wait-ForUrl "frontend" (Get-ServiceUrl "frontend") 30
    }
    "all" {
      Stop-All
      Start-All
    }
    default {
      throw "unknown service: $Target"
    }
  }
}

function Show-Status {
  foreach ($Name in @("backend", "frontend")) {
    if (Test-Running $Name) {
      $PidValue = Get-Content (Get-PidFile $Name)
      Write-Output ("{0,-8} running pid={1} log={2}" -f $Name, $PidValue, ((Get-LogPaths $Name) -join ","))
    } elseif (Test-Url (Get-ServiceUrl $Name)) {
      Write-Output ("{0,-8} reachable external url={1}" -f $Name, (Get-ServiceUrl $Name))
    } else {
      Write-Output ("{0,-8} stopped" -f $Name)
    }
  }
  Show-Urls
}

function Show-Logs([string]$Target) {
  if ($Target -notin @("backend", "frontend", "all")) {
    throw "unknown service: $Target"
  }
  $Paths = Get-LogPaths $Target
  foreach ($Path in $Paths) {
    if (-not (Test-Path $Path)) {
      New-Item -ItemType File -Force -Path $Path | Out-Null
    }
  }
  Get-Content -Tail 80 -Wait $Paths
}

function Open-Frontend {
  Start-Process "http://127.0.0.1:$FrontendPort"
}

function Show-Urls {
  @"
Frontend: http://127.0.0.1:$FrontendPort
Backend:  http://127.0.0.1:$BackendPort
API docs: http://127.0.0.1:$BackendPort/docs
"@
}

switch ($Command) {
  "up" { Start-All }
  "stop" { Stop-All }
  "restart" { Restart-Services $Service }
  "status" { Show-Status }
  "logs" { Show-Logs $Service }
  "open" { Open-Frontend }
  "urls" { Show-Urls }
  "help" { Show-Usage }
  "-h" { Show-Usage }
  "--help" { Show-Usage }
  default {
    Write-Error "unknown command: $Command"
    Show-Usage
    exit 2
  }
}
