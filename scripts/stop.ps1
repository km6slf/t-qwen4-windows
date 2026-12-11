# Stop llama-server and the relay started by start.ps1 (needed after start.ps1 -Detach).
$root = Split-Path $PSScriptRoot -Parent
$pidFile = Join-Path $root "logs\pids.json"
if (Test-Path $pidFile) {
    $ids = Get-Content $pidFile -Raw | ConvertFrom-Json
    foreach ($id in @($ids.relay, $ids.server)) {
        $p = Get-Process -Id $id -ErrorAction SilentlyContinue
        if ($p -and $p.ProcessName -match '^(python|llama-server)') { Stop-Process -Id $id -Confirm:$false; Write-Host "Stopped $($p.ProcessName) ($id)" }
    }
    Remove-Item $pidFile
} else {
    Write-Host "No pids.json: nothing started by start.ps1 is recorded."
}
