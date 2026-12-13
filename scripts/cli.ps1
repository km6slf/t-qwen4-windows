# t-qwen4-windows <command>: the commands of this folder in one place (bin\t-qwen4-windows.cmd runs this).
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$cmd = if ($args.Count) { "$($args[0])".ToLower() } else { "help" }
$rest = if ($args.Count -gt 1) { $args[1..($args.Count - 1)] } else { @() }
function Run-Script([string]$name) { & (Join-Path $PSScriptRoot $name) @rest; exit $LASTEXITCODE }
switch ($cmd) {
    "launch"  { Run-Script "launch.ps1" }
    "connect" { Run-Script "connect.ps1" }
    "start"   { Run-Script "start.ps1" }
    "stop"    { Run-Script "stop.ps1" }
    "update"  { Run-Script "update.ps1" }
    "status"  {
        try {
            $p = Invoke-RestMethod -TimeoutSec 3 http://127.0.0.1:8070/props
            Write-Host ("T-Qwen4 is running: http://127.0.0.1:8070/v1, context {0:N0} tokens." -f [int]$p.default_generation_settings.n_ctx)
        } catch { Write-Host "T-Qwen4 is not running. Start it: t-qwen4-windows launch opencode   (or: t-qwen4-windows start)" }
        & (Join-Path $PSScriptRoot "connect.ps1")
    }
    default {
        Write-Host "t-qwen4-windows <command>"
        Write-Host ""
        Write-Host "  launch [opencode|hermes|openclaw]   start the model if needed, set the app up on first use, open it here"
        Write-Host "  connect <app|all> [-Install]        set up (or install) an app for the running model"
        Write-Host "  start [-Detach]                     start the model in this window (Ctrl+C stops it)"
        Write-Host "  stop                                stop a model started with -Detach"
        Write-Host "  status                              is the model running, which apps are installed"
        Write-Host "  update                              get the newest scripts from GitHub and reconnect the apps"
        Write-Host ""
        Write-Host "Folder: $root"
    }
}
