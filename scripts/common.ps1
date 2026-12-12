# Shared helpers, dot-sourced by the other scripts.

# Put the CUDA runtime DLLs on PATH: CUDA_PATH if set, else the newest toolkit installed.
# CUDA 13 keeps its DLLs in bin\x64, CUDA 12 in bin. A portable build (the release zip, or a build with the runtime
# DLLs copied next to llama-server.exe) needs no toolkit: Windows finds the DLLs in the program's own folder.
function Use-Cuda {
    $bin = Join-Path (Split-Path $PSScriptRoot -Parent) "llama.cpp\build\bin"
    if (Get-ChildItem $bin -Filter "cudart64_*.dll" -ErrorAction SilentlyContinue) { return $bin }
    $cuda = $env:CUDA_PATH
    if (-not $cuda -or -not (Test-Path $cuda)) {
        $cuda = (Get-ChildItem "C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA" -Directory -ErrorAction SilentlyContinue |
            Sort-Object { [version]($_.Name.TrimStart('v')) } -Descending | Select-Object -First 1).FullName
    }
    if (-not $cuda) { throw "CUDA runtime not found: install the CUDA Toolkit 12.8+, or use the portable build from the GitHub release." }
    $env:PATH = "$cuda\bin\x64;$cuda\bin;$env:PATH"
    return $cuda
}

# Total and in-use memory (MiB) of the first NVIDIA GPU.
function Get-GpuMemory {
    $line = (nvidia-smi --query-gpu=name,memory.total,memory.used --format=csv,noheader,nounits | Select-Object -First 1)
    if (-not $line) { throw "nvidia-smi found no NVIDIA GPU." }
    $f = $line.Split(',') | ForEach-Object { $_.Trim() }
    [pscustomobject]@{ Name = $f[0]; TotalMiB = [int]$f[1]; UsedMiB = [int]$f[2] }
}

# GPU memory model for T-Qwen4-35B-A3B, fitted to measurements on an RTX 5070 Ti Laptop (CUDA 13.5):
#   weights + buffers with all experts on the GPU : 9124 MiB
#   each layer whose routed experts stay in RAM   : -175 MiB  (40 layers; --n-cpu-moe)
#   per token of context                          : KV (10 attention layers x 2 heads x 256 x K+V) + ~2 KiB compute
$script:KvBytes = @{ "f16" = 1.0; "q8_0" = 34.0 / 64; "q4_0" = 18.0 / 64 }
function Get-ModelGpuMiB([int]$Ctx, [int]$CpuMoe, [string]$K = "f16", [string]$V = "f16") {
    $perToken = 0.00977 * $script:KvBytes[$K] + 0.00977 * $script:KvBytes[$V] + 0.0019
    return [int](9124 - 175 * $CpuMoe + $perToken * $Ctx)
}

# Pick context size and expert offload for the free GPU memory. Experts in RAM cost far more speed
# (129 -> 38 tok/s for the first 10 layers) than a shorter context does, so with no context given:
# shrink the context first (down to $MinCtx), then move experts to RAM. A given context is kept as is.
function Get-FitPlan([int]$BudgetMiB, [int]$Ctx = 0, [int]$CpuMoe = -1, [string]$K = "f16", [string]$V = "f16",
                     [int]$MaxCtx = 98304, [int]$MinCtx = 32768) {
    $ctxs = if ($Ctx -gt 0) { @($Ctx) } else { @(for ($c = $MaxCtx; $c -ge $MinCtx; $c -= 8192) { $c }) }
    $moes = if ($CpuMoe -ge 0) { @($CpuMoe) } else { 0..40 }
    foreach ($m in $moes) {          # fewest experts in RAM first ...
        foreach ($c in $ctxs) {      # ... then the largest context that fits
            if ((Get-ModelGpuMiB $c $m $K $V) -le $BudgetMiB) { return [pscustomobject]@{ Ctx = $c; CpuMoe = $m; Fits = $true } }
        }
    }
    # nothing fits: everything in RAM at the smallest context; Windows will spill (slow) but it runs
    return [pscustomobject]@{ Ctx = $ctxs[-1]; CpuMoe = $moes[-1]; Fits = $false }
}
