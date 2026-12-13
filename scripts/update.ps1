# Update this folder from GitHub: t-qwen4-windows update   (or .\scripts\update.ps1)
#  1. stops if a file that came from GitHub was changed here (it lists them; nothing is overwritten)
#  2. pulls the new scripts with git (the model files, the runner in llama.cpp\build\bin and logs\ are not in git
#     and stay as they are) and shows what changed
#  3. reconnects the apps connected before (connect.ps1), so their settings match the new version: now if the model
#     runs, otherwise on their next launch
#  4. prints the next steps (restart the model if it runs, so the new start scripts are used)
param([switch]$NoConnect)
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot "common.ps1")
function Say($m) { Write-Host $m }

if (-not (Get-Command git -ErrorAction SilentlyContinue)) { throw "Git is not installed: winget install Git.Git, then open a new terminal and run this again." }
if (-not (Test-Path (Join-Path $root ".git"))) {
    throw "$root is not a git checkout (it was copied, not cloned). Clone it again: git clone https://github.com/km6slf/t-qwen4-windows, then move the models folder and llama.cpp\build\bin into the new folder."
}
Push-Location $root
try {
    $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    $changed = @(git status --porcelain --untracked-files=no 2>$null)
    if ($changed) {
        Say "These files were changed in this folder, so the update stopped (nothing was changed):"
        $changed | ForEach-Object { Say "  $_" }
        Say "Keep your changes: git stash, then run the update again (git stash pop puts them back)."
        Say "Drop them:         git checkout -- .   then run the update again."
        exit 1
    }
    $before = (git rev-parse HEAD 2>$null).Trim()
    Say "Checking GitHub for updates ..."
    $pull = git pull --ff-only 2>&1 | ForEach-Object { "$_" }
    $code = $LASTEXITCODE
    $ErrorActionPreference = $old
    if ($code -ne 0) { Say ($pull -join "`n"); throw "git pull failed (see above)." }
    $after = (git rev-parse HEAD).Trim()
    if ($before -eq $after) { Say "Already up to date."; exit 0 }
    Say "Updated. What changed:"
    git log --format="  %h %s" "$before..$after"
    $files = @(git diff --name-only "$before..$after")
} finally { Pop-Location }

$next = New-Object System.Collections.Generic.List[string]
$running = $false
try { $running = (Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 http://127.0.0.1:8070/health).StatusCode -eq 200 } catch {}
$connectedFile = Join-Path $root "logs\connected.json"
$apps = @()
if (Test-Path $connectedFile) { try { $apps = @((Get-Content -Raw $connectedFile | ConvertFrom-Json).PSObject.Properties.Name) } catch {} }

if ($apps -and -not $NoConnect) {
    if ($running) {
        Say ""
        Say "Reconnecting $($apps -join ', ') so their settings match the new version ..."
        & (Join-Path $PSScriptRoot "connect.ps1") -App $apps -NoCheck
    } else {
        $next.Add("Your apps ($($apps -join ', ')) are reconnected the next time you launch them.")
    }
}
if ($running -and ($files | Where-Object { $_ -match '^scripts/(start|common|context-relay)' })) {
    $next.Add("The model is running on the old start scripts: close the 'T-Qwen4 server' window (or run t-qwen4-windows stop), then launch again.")
}
$next.Add("Launch an app: t-qwen4-windows launch opencode   (or hermes, openclaw), or the 'OpenCode + T-Qwen4' desktop shortcut.")
Say ""
Say "Next steps"
$n = 1; foreach ($l in $next) { Say "  $n. $l"; $n++ }
