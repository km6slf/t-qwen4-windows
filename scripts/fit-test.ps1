# Find the largest context that loads fully on the GPU for each KV cache type.
# Starts llama-server at increasing -c values, records GPU memory once it is listening, then stops it.
# Writes results to logs\fit-test.csv.
param(
    [int[]]$Contexts = @(32768, 65536, 98304, 131072, 196608, 262144),
    [string[]]$KvTypes = @("f16/f16", "q8_0/q8_0", "q8_0/q4_0", "q4_0/q4_0"),
    [int]$TimeoutSec = 180
)
$root = Split-Path $PSScriptRoot -Parent
$logs = Join-Path $root "logs"; New-Item -ItemType Directory -Force $logs | Out-Null
. (Join-Path $PSScriptRoot "common.ps1"); Use-Cuda | Out-Null
$bin = Join-Path $root "llama.cpp\build\bin\llama-server.exe"
$m   = Join-Path $root "models\T-Qwen4-35B-A3B-00001-of-00002.gguf"
$ple = Join-Path $root "models\T-Qwen4-35B-A3B-00002-of-00002.gguf"

function Get-GpuMiB { [int](nvidia-smi --query-gpu=memory.used --format=csv,noheader,nounits) }

$csv = Join-Path $logs "fit-test.csv"
"k,v,ctx,result,gpu_mib,baseline_mib,decode_tps" | Out-File -Encoding utf8 $csv
foreach ($kv in $KvTypes) {
    $k, $v = $kv.Split("/")
    foreach ($ctx in $Contexts) {
        $base = Get-GpuMiB
        $log  = Join-Path $logs "fit-$k-$v-$ctx.log"
        $p = Start-Process -FilePath $bin -PassThru -WindowStyle Hidden `
            -RedirectStandardError $log -RedirectStandardOutput "$log.out" -ArgumentList @(
            "-m", "`"$m`"", "--ple", "`"$ple`"", "-ot", "per_layer_token_embd=CPU",
            "-ngl", "99", "-fa", "on", "-c", "$ctx", "-np", "1", "--fit", "off",
            "-ctk", $k, "-ctv", $v, "--host", "127.0.0.1", "--port", "8091")
        $result = "timeout"; $deadline = (Get-Date).AddSeconds($TimeoutSec)
        while ((Get-Date) -lt $deadline) {
            Start-Sleep 2
            if ($p.HasExited) { $result = "failed"; break }
            if (Select-String -Path $log -Pattern "listening on" -Quiet) { $result = "ok"; break }
        }
        $used = ""; $tps = ""
        if ($result -eq "ok") {
            $used = Get-GpuMiB
            # Windows can silently spill VRAM into shared system memory; a speed drop reveals it
            $body = '{"prompt":"Count from 1 to 200, separated by commas:","n_predict":256,"temperature":0}'
            try {
                $r = Invoke-RestMethod -Uri http://127.0.0.1:8091/completion -Method Post -Body $body -ContentType "application/json" -TimeoutSec 120
                $tps = [math]::Round($r.timings.predicted_per_second, 1)
            } catch { $tps = "err" }
        }
        if (-not $p.HasExited) { Stop-Process -Id $p.Id -Confirm:$false; $p.WaitForExit() }
        Start-Sleep 2
        # Treat a decode speed under half of this KV type's first result as a spill into system memory
        if ($result -eq "ok" -and $tps -ne "err") {
            if ($ctx -eq $Contexts[0]) { $firstTps = [double]$tps }
            elseif ([double]$tps -lt $firstTps / 2) { $result = "spilled" }
        }
        "$k,$v,$ctx,$result,$used,$base,$tps" | Tee-Object -Append -FilePath $csv
        if ($result -ne "ok") { break }   # larger contexts will not fit either
    }
}
