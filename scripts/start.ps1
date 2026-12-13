# Start T-Qwen4-35B-A3B with the continuation relay.
#   llama-server : 127.0.0.1:8071  (f16 KV cache; context and expert offload sized to the free GPU memory:
#                                   96k all-GPU on 12 GB, 32k with 26 layers' experts in RAM on 6 GB)
#   relay        : 127.0.0.1:8070  <- point your client here (OpenAI-compatible, /v1)
# The relay drafts handoffs\*.md at 73% of the context (72k of 96k) and compacts to handoff + recent turns at 90%.
# Ctrl+C or closing the window stops both (a job object ends them even when the window is closed); -Detach starts them and returns (stop with stop.ps1).
param(
    [int]$Ctx = 0,                    # 0 = largest that fits (up to 96k, at least 32k)
    [ValidateSet("f16","q8_0","q4_0")][string]$K = "f16",
    [ValidateSet("f16","q8_0","q4_0")][string]$V = "f16",
    [int]$HandoffAt = 0,              # 0 = 73% of the context
    [int]$CompactAt = 0,              # 0 = 90% of the context
    [int]$KeepTurns = 4,
    [int]$Port = 8070,
    [int]$ServerPort = 8071,
    [int]$CacheRamMiB = 8192,         # RAM prompt cache: lets OpenCode and the browser panel take turns without re-reading
    [int]$CpuMoe = -1,                # routed experts of the first N of 40 layers stay in system RAM; -1 = as few as fit
    [int]$ReserveMiB = 400,           # GPU memory left free; raise it if Windows still spills (decode drops below ~10 tok/s)
    [switch]$Detach                   # start both and return; stop later with stop.ps1
)
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$logs = Join-Path $root "logs"; New-Item -ItemType Directory -Force $logs | Out-Null
. (Join-Path $PSScriptRoot "common.ps1")
Use-Cuda | Out-Null

# VRAM check: size the context and the expert offload to the GPU memory that is free now
$gpu = Get-GpuMemory
$budget = $gpu.TotalMiB - $gpu.UsedMiB - $ReserveMiB
$plan = Get-FitPlan -BudgetMiB $budget -Ctx $Ctx -CpuMoe $CpuMoe -K $K -V $V
$Ctx = $plan.Ctx; $CpuMoe = $plan.CpuMoe
$need = Get-ModelGpuMiB $Ctx $CpuMoe $K $V
Write-Host ("GPU: {0}, {1} of {2} MiB in use by other programs." -f $gpu.Name, $gpu.UsedMiB, $gpu.TotalMiB)
Write-Host ("Plan: context {0:N0} tokens, experts of {1} of 40 layers in system RAM, ~{2} MiB on the GPU." -f $Ctx, $CpuMoe, $need)
if ($CpuMoe -gt 0) { Write-Host "  (experts in RAM make generation slower: ~38 tok/s at 10 layers, ~16 at 30, vs ~129 all on GPU)" }
if (-not $plan.Fits) {
    Write-Warning "The model does not fit in the free GPU memory even with all experts in RAM. Close other GPU apps; Windows will spill into shared memory and run very slowly."
} elseif ($gpu.UsedMiB -gt 800) {
    Write-Warning "$($gpu.UsedMiB) MiB of GPU memory is used by other programs; closing them would allow more context or speed."
}
$ramGiB = [math]::Round((Get-CimInstance Win32_ComputerSystem).TotalPhysicalMemory / 1GB)
if ($ramGiB -lt 32) { Write-Warning "$ramGiB GB of RAM: 32 GB or more is recommended (the 21.8 GB per-layer table is read from RAM)." }
if ($HandoffAt -le 0) { $HandoffAt = [int]($Ctx * 0.73) }
if ($CompactAt -le 0) { $CompactAt = [int]($Ctx * 0.90) }

$m   = Join-Path $root "models\T-Qwen4-35B-A3B-00001-of-00002.gguf"
$ple = Join-Path $root "models\T-Qwen4-35B-A3B-00002-of-00002.gguf"
$srvLog = Join-Path $logs "server.log"
$server = Start-Process -FilePath (Join-Path $root "llama.cpp\build\bin\llama-server.exe") -PassThru -WindowStyle Hidden `
    -RedirectStandardError $srvLog -RedirectStandardOutput "$srvLog.out" -ArgumentList @(
    "-m", "`"$m`"", "--ple", "`"$ple`"", "-ot", "per_layer_token_embd=CPU",
    "-ngl", "99", "-fa", "on", "-c", "$Ctx", "-np", "1", "--fit", "off",
    "-ctk", $K, "-ctv", $V, "--jinja", "--cache-ram", "$CacheRamMiB", "--n-cpu-moe", "$CpuMoe",
    "--temp", "1.0", "--top-p", "0.95", "--top-k", "20", "--min-p", "0",
    "--cors-origins", "localhost",   # only the relay talks to llama-server; websites may not
    "--host", "127.0.0.1", "--port", "$ServerPort")
# not detached: both end with this window, even when it is closed with its close button
$job = if (-not $Detach) { New-KillOnCloseJob } else { $null }
if ($job) { [TQwen4.Job]::Add($job, $server.Handle) }
try {
    Write-Host "Loading model (log: $srvLog) ..."
    $deadline = (Get-Date).AddMinutes(5)
    while ($true) {
        if ($server.HasExited) { throw "llama-server exited; see $srvLog" }
        try { if ((Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:$ServerPort/health").StatusCode -eq 200) { break } } catch {}
        if ((Get-Date) -gt $deadline) { throw "llama-server did not become ready in 5 minutes; see $srvLog" }
        Start-Sleep 2
    }
    $used = (Get-GpuMemory).UsedMiB
    Write-Host "Model loaded: GPU memory $used of $($gpu.TotalMiB) MiB."
    if ($used -gt $gpu.TotalMiB - 150) { Write-Warning "GPU memory is full: Windows may be spilling into shared memory (slow). Try -ReserveMiB $($ReserveMiB + 400)." }

    # The relay runs in its own hidden console, like llama-server, so a Ctrl+C that another program sends to
    # this console (OpenCode does on exit) cannot stop it. This window stops both on its own Ctrl+C or close.
    $python = Find-Python
    $relayLog = Join-Path $logs "relay.log"
    $relay = Start-Process -FilePath $python -PassThru -WindowStyle Hidden `
        -RedirectStandardOutput $relayLog -RedirectStandardError "$relayLog.err" -ArgumentList @(
        "-u", "`"$(Join-Path $PSScriptRoot 'context-relay.py')`"", "--listen", "127.0.0.1:$Port",
        "--upstream", "http://127.0.0.1:$ServerPort", "--handoff-at", "$HandoffAt", "--compact-at", "$CompactAt",
        "--keep-turns", "$KeepTurns")
    if ($job) { [TQwen4.Job]::Add($job, $relay.Handle) }
    $deadline = (Get-Date).AddSeconds(30)
    while ($true) {
        if ($relay.HasExited) { throw "the relay exited; see $relayLog.err" }
        try { if ((Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:$Port/health").StatusCode -eq 200) { break } } catch {}
        if ((Get-Date) -gt $deadline) { throw "the relay did not start; see $relayLog.err" }
        Start-Sleep 1
    }
    @{ server = $server.Id; relay = $relay.Id } | ConvertTo-Json | Out-File -Encoding utf8 (Join-Path $logs "pids.json")
    Write-Host "Ready. Client endpoint: http://127.0.0.1:$Port/v1   (relay log: $relayLog)"
    Show-NextSteps -Logs $logs -Ctx $Ctx -Detached:$Detach
    if ($Detach) { $keep = $true; Write-Host "Detached: stop with scripts\stop.ps1"; return }

    Write-Host "Press Ctrl+C or close this window to stop the model."
    $shown = 0
    while (-not $server.HasExited -and -not $relay.HasExited) {
        $lines = @(Get-Content $relayLog -ErrorAction SilentlyContinue)
        if ($lines.Count -gt $shown) { $lines[$shown..($lines.Count - 1)] | ForEach-Object { Write-Host $_ }; $shown = $lines.Count }
        Start-Sleep 1
    }
    if ($server.HasExited) { Write-Host "llama-server exited; see $srvLog" } else { Write-Host "The relay exited; see $relayLog.err" }
}
finally {
    if (-not $keep) {
        foreach ($p in @($relay, $server)) { if ($p -and -not $p.HasExited) { Stop-Process -Id $p.Id -Confirm:$false } }
        Write-Host "Stopped."
    }
}
