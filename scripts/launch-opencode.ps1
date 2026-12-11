# Desktop launcher: T-Qwen4-35B-A3B (llama.cpp + continuation relay) with OpenCode.
#  1. frees the GPU: unloads LM Studio models, and stops Strata if -StrataProfile is given
#  2. starts llama-server + relay (start.ps1) in their own window
#  3. makes T-Qwen4 OpenCode's default model for this run (restarts OpenCode's background service with an
#     OPENCODE_CONFIG_CONTENT overlay; opencode.json keeps its own default). Skipped if an OpenCode window is open.
#  4. opens OpenCode in a new terminal window
param(
    [string]$Project = $HOME,          # folder OpenCode opens in
    [string]$StrataProfile = ""        # a Strata runtime profile to stop first, if you use Strata
)
$ErrorActionPreference = "Continue"
$root  = Split-Path $PSScriptRoot -Parent
$model = "tqwen4/t-qwen4-35b-a3b"
$Host.UI.RawUI.WindowTitle = "T-Qwen4 launcher"
function Say($m) { Write-Host "[launcher] $m" }

# 0. already running?
$running = $false
try { $running = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 http://127.0.0.1:8070/health).StatusCode -eq 200 } catch {}

if (-not $running) {
    # 1. free the GPU
    $strata = Get-Command strata -ErrorAction SilentlyContinue
    if ($strata -and $StrataProfile) {
        $st = & strata runtime status --profile $StrataProfile 2>$null
        if ($st -and $st -notmatch "stopped") { Say "Stopping Strata ($StrataProfile) ..."; & strata runtime stop --profile $StrataProfile | Out-Null }
    }
    if (Get-Command lms -ErrorAction SilentlyContinue) {
        $loaded = & lms ps 2>$null
        if ($loaded -and ($loaded -notmatch "No models are currently loaded")) { Say "Unloading LM Studio models ..."; & lms unload --all | Out-Null }
    }

    # 2. llama-server + relay in their own window (a separate console, so other programs' Ctrl+C cannot stop it)
    Say "Starting T-Qwen4 server + relay ..."
    Start-Process powershell -WindowStyle Minimized -ArgumentList @(
        "-NoProfile", "-ExecutionPolicy", "Bypass", "-NoExit", "-Command",
        "`$Host.UI.RawUI.WindowTitle = 'T-Qwen4 server (Ctrl+C to stop)'; & '$root\scripts\start.ps1'")
    $deadline = (Get-Date).AddMinutes(5)
    while (-not $running -and (Get-Date) -lt $deadline) {
        Start-Sleep 2
        try { $running = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 http://127.0.0.1:8070/health).StatusCode -eq 200 } catch {}
    }
    if (-not $running) { Say "The server did not start. See $root\logs\server.log and the 'T-Qwen4 server' window."; Read-Host "Press Enter to close"; exit 1 }
}
Say "Model ready at http://127.0.0.1:8070/v1"

# 3. T-Qwen4 as OpenCode's default for this run
$clients = Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" | Where-Object { $_.CommandLine -notmatch '\bserve\b' }
if ($clients) {
    Say "An OpenCode window is already open, so its background service was left alone. In OpenCode, pick '$model' with /models."
} else {
    $env:OPENCODE_CONFIG_CONTENT = "{`"model`":`"$model`"}"
    & opencode service restart | Out-Null
    Remove-Item Env:OPENCODE_CONFIG_CONTENT
    Say "OpenCode's default model for this run: $model"
}

# 4. OpenCode in a new terminal window
if (Get-Command wt -ErrorAction SilentlyContinue) {
    # one quoted argument string: Start-Process does not quote array elements that contain spaces
    # `opencode` is an npm shim (opencode.cmd/.ps1), which Windows Terminal cannot start directly: run it via PowerShell
    Start-Process wt -ArgumentList "-w new --title `"OpenCode - T-Qwen4`" -d `"$Project`" powershell -NoExit -Command opencode"
} else {
    Start-Process powershell -WorkingDirectory $Project -ArgumentList @("-NoExit", "-Command", "opencode")
}
Say "OpenCode started. Close the 'T-Qwen4 server' window (or press Ctrl+C in it) to stop the model."
Start-Sleep 4
