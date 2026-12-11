# Measure GPU memory and speed when part of the experts stay in system RAM (--n-cpu-moe N), to pick
# settings for GPUs smaller than 12 GB. Writes logs\small-gpu.csv.
#   .\small-gpu-test.ps1 -CpuMoe 20,26,30,34,40 -Ctx 32768
param(
    [int[]]$CpuMoe = @(20, 26, 30, 34, 40),
    [int]$Ctx = 32768,
    [int]$Port = 8091
)
$root = Split-Path $PSScriptRoot -Parent
$logs = Join-Path $root "logs"; New-Item -ItemType Directory -Force $logs | Out-Null
. (Join-Path $PSScriptRoot "common.ps1"); Use-Cuda | Out-Null
$bin = Join-Path $root "llama.cpp\build\bin\llama-server.exe"
$m   = Join-Path $root "models\T-Qwen4-35B-A3B-00001-of-00002.gguf"
$ple = Join-Path $root "models\T-Qwen4-35B-A3B-00002-of-00002.gguf"
function Get-GpuMiB { [int](nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits) }

# an ~8k-token prompt for prompt speed
$words = "river mountain lantern harbor copper meadow signal orchard granite violet beacon canyon thunder willow".Split(" ")
$rng = New-Object System.Random 3
$long = -join (1..6000 | ForEach-Object { $words[$rng.Next($words.Length)] + " " })

$csv = Join-Path $logs "small-gpu.csv"
"cpu_moe,ctx,gpu_mib_model,prompt_tps,decode_tps" | Out-File -Encoding utf8 $csv
foreach ($n in $CpuMoe) {
    $base = Get-GpuMiB
    $log = Join-Path $logs "small-gpu-$n.log"
    $p = Start-Process -FilePath $bin -PassThru -WindowStyle Hidden -RedirectStandardError $log -RedirectStandardOutput "$log.out" -ArgumentList @(
        "-m", "`"$m`"", "--ple", "`"$ple`"", "-ot", "per_layer_token_embd=CPU", "--n-cpu-moe", "$n",
        "-ngl", "99", "-fa", "on", "-c", "$Ctx", "-np", "1", "--fit", "off", "--host", "127.0.0.1", "--port", "$Port")
    $ready = $false
    foreach ($i in 1..120) {
        if ($p.HasExited) { break }
        try { if ((Invoke-WebRequest -UseBasicParsing -TimeoutSec 2 "http://127.0.0.1:$Port/health").StatusCode -eq 200) { $ready = $true; break } } catch {}
        Start-Sleep 2
    }
    if (-not $ready) { "$n,$Ctx,failed,," | Tee-Object -Append -FilePath $csv; if (-not $p.HasExited) { Stop-Process -Id $p.Id }; continue }
    $used = (Get-GpuMiB) - $base
    $u = "http://127.0.0.1:$Port/completion"
    $pp = Invoke-RestMethod -Uri $u -Method Post -ContentType "application/json" -TimeoutSec 600 `
        -Body (@{ prompt = $long; n_predict = 1; cache_prompt = $false } | ConvertTo-Json)
    $tg = Invoke-RestMethod -Uri $u -Method Post -ContentType "application/json" -TimeoutSec 600 `
        -Body (@{ prompt = "Write a short story about a lighthouse keeper."; n_predict = 256; temperature = 0.7 } | ConvertTo-Json)
    $peak = (Get-GpuMiB) - $base
    "$n,$Ctx,$([Math]::Max($used,$peak)),$([Math]::Round($pp.timings.prompt_per_second,0)),$([Math]::Round($tg.timings.predicted_per_second,1))" | Tee-Object -Append -FilePath $csv
    Stop-Process -Id $p.Id; $p.WaitForExit(); Start-Sleep 3
}
