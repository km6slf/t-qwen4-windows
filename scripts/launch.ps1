# Launch an app on T-Qwen4: t-qwen4-windows launch [opencode|hermes|openclaw]
#  1. frees the GPU (unloads LM Studio models; stops a Strata runtime if -StrataProfile is given)
#  2. starts the model (start.ps1) in its own minimized window, unless it is already running
#  3. connects the app (connect.ps1: installs it at the tested version if missing, after asking) when it was never
#     connected or was connected for another context size
#  4. OpenCode only: makes T-Qwen4 the default for this run (restarts OpenCode's background service with an
#     OPENCODE_CONFIG_CONTENT overlay; opencode.json keeps its own default). Skipped if an OpenCode window is open.
#  5. opens the app in a new terminal window, in -Project (default: the current folder)
param(
    [Parameter(Position = 0)][ValidateSet("opencode", "hermes", "openclaw")][string]$App = "opencode",
    [string]$Project = (Get-Location).Path,   # folder the app opens in
    [string]$StrataProfile = "",              # a Strata runtime profile to stop first, if you use Strata
    [switch]$NoOpen                           # do everything but open the app (prints its command)
)
$ErrorActionPreference = "Continue"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot "common.ps1")
$titles = @{ opencode = "OpenCode"; hermes = "Hermes"; openclaw = "OpenClaw" }
$Host.UI.RawUI.WindowTitle = "T-Qwen4 launcher"
function Say($m) { Write-Host "[launcher] $m" }
function Test-Relay { try { return (Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 http://127.0.0.1:8070/health).StatusCode -eq 200 } catch { return $false } }

# 1-2. the model
$running = Test-Relay
if (-not $running) {
    $strata = Get-Command strata -ErrorAction SilentlyContinue
    if ($strata -and $StrataProfile) {
        $st = & strata runtime status --profile $StrataProfile 2>$null
        if ($st -and $st -notmatch "stopped") { Say "Stopping Strata ($StrataProfile) ..."; & strata runtime stop --profile $StrataProfile | Out-Null }
    }
    if (Get-Command lms -ErrorAction SilentlyContinue) {
        $loaded = & lms ps 2>$null
        if ($loaded -and ($loaded -notmatch "No models are currently loaded")) { Say "Unloading LM Studio models ..."; & lms unload --all | Out-Null }
    }
    # its own window (a separate console, so other programs' Ctrl+C cannot stop it); closing that window stops the model
    Say "Starting T-Qwen4 ..."
    Start-Process powershell -WindowStyle Minimized -ArgumentList @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-NoExit", "-Command",
        "`$Host.UI.RawUI.WindowTitle = 'T-Qwen4 server (close this window to stop the model)'; & '$root\scripts\start.ps1'")
    $deadline = (Get-Date).AddMinutes(5)
    while (-not $running -and (Get-Date) -lt $deadline) { Start-Sleep 2; $running = Test-Relay }
    if (-not $running) { Say "The model did not start. See $root\logs\server.log and the 'T-Qwen4 server' window."; Read-Host "Press Enter to close"; exit 1 }
}
$ctx = 0
try { $ctx = [int](Invoke-RestMethod -TimeoutSec 3 http://127.0.0.1:8070/props).default_generation_settings.n_ctx } catch {}
Say ("Model ready at http://127.0.0.1:8070/v1 (context {0:N0} tokens)" -f $ctx)

# 3. connected for this context?
function Get-Connected([string]$id) {
    $f = Join-Path $root "logs\connected.json"
    if (-not (Test-Path $f)) { return $null }
    try { return (Get-Content -Raw $f | ConvertFrom-Json).$id } catch { return $null }
}
$c = Get-Connected $App
if (-not $c -or [int]$c.ctx -ne $ctx -or "$($c.setup)" -ne (Get-SetupVersion) -or -not (Get-Command $App -ErrorAction SilentlyContinue)) {
    Say "Setting up $($titles[$App]) for T-Qwen4 ..."
    & (Join-Path $PSScriptRoot "connect.ps1") $App -NoCheck
    Refresh-UserPath
    $c = Get-Connected $App
    if (-not $c -or [int]$c.ctx -ne $ctx) { Say "$($titles[$App]) is not set up; see the lines above."; Read-Host "Press Enter to close"; exit 1 }
}
$run = "$($c.run)"

# 4. OpenCode: T-Qwen4 as the default for this run
if ($App -eq "opencode") {
    $model = "tqwen4/t-qwen4-35b-a3b"
    $clients = Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" | Where-Object { $_.CommandLine -notmatch '\bserve\b' }
    if ($clients) {
        Say "An OpenCode window is already open, so its background service was left alone. In OpenCode, pick '$model' with /models."
    } else {
        $env:OPENCODE_CONFIG_CONTENT = "{`"model`":`"$model`"}"
        Start-Process "opencode" -ArgumentList @("service", "restart") -WindowStyle Hidden -Wait
        Remove-Item Env:OPENCODE_CONFIG_CONTENT
    }
}

# 5. the app in a new terminal window
if ($NoOpen) { Say "Ready to run: $run   (in $Project)"; return }
$title = "$($titles[$App]) - T-Qwen4"
if (Get-Command wt -ErrorAction SilentlyContinue) {
    # one quoted argument string: Start-Process does not quote array elements that contain spaces. The apps are npm
    # .cmd shims or Python launchers, which Windows Terminal cannot start directly: run them via PowerShell.
    Start-Process wt -ArgumentList "-w new --title `"$title`" -d `"$Project`" powershell -NoExit -Command $run"
} else {
    Start-Process powershell -WorkingDirectory $Project -ArgumentList @("-NoExit", "-Command", "`$Host.UI.RawUI.WindowTitle = '$title'; $run")
}
Say "$($titles[$App]) started. Close the 'T-Qwen4 server' window to stop the model."
Start-Sleep 4
