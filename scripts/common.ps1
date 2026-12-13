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

# The lines start.ps1 ends with: what to do now that the model runs. connect.ps1 records in logs\connected.json the
# context it set each app up for and the command that runs the app; an app set up for another context is named here.
function Show-NextSteps([string]$Logs, [int]$Ctx, [switch]$Detached) {
    $apps = @()
    $file = Join-Path $Logs "connected.json"
    if (Test-Path $file) {
        try {
            $j = Get-Content -Raw $file | ConvertFrom-Json
            foreach ($p in $j.PSObject.Properties) { $apps += [pscustomobject]@{ Id = $p.Name; Ctx = [int]$p.Value.ctx; Run = "$($p.Value.run)" } }
        } catch {}
    }
    $stale = @($apps | Where-Object { $_.Ctx -ne $Ctx })
    $n = 1
    Write-Host ""
    Write-Host "Next steps"
    if (-not $apps) {
        Write-Host "  $n. Connect an app (once): .\scripts\connect.ps1 opencode   (or hermes, openclaw, all; it installs a missing app)"; $n++
        Write-Host "  $n. Then run it in your project folder: opencode   (Hermes: hermes, OpenClaw: openclaw tui --local)"; $n++
    } else {
        if ($stale) {
            Write-Host ("  $n. The context is {0:N0} tokens this time; reconnect what was set up for another size: .\scripts\connect.ps1 {1}" -f $Ctx, (($stale | ForEach-Object Id) -join ' ')); $n++
        }
        Write-Host ("  $n. Run your app in your project folder: " + (($apps | ForEach-Object Run) -join "   |   ")); $n++
        $others = @("opencode", "hermes", "openclaw" | Where-Object { $_ -notin @($apps | ForEach-Object Id) })
        if ($others) {
            $line = ".\scripts\connect.ps1 " + $others[0]
            if ($others.Count -gt 1) { $line += "   (or " + (($others | Select-Object -Skip 1) -join ", ") + ")" }
            Write-Host "  $n. Connect another app: $line"; $n++
        }
    }
    if ($Detached) { Write-Host "  $n. Stop the model when you are done: .\scripts\stop.ps1" }
    else { Write-Host "  $n. Stop the model when you are done: press Ctrl+C here." }
    Write-Host ""
}

# A Windows job object that ends its processes when this PowerShell ends, however it ends: Ctrl+C, the window's
# close button, a crash. (Closing the window kills PowerShell before a finally block runs, so without this
# llama-server and the relay kept running and held the GPU.) Processes they start join the job too.
function New-KillOnCloseJob {
    if (-not ("TQwen4.Job" -as [type])) {
        Add-Type -Namespace TQwen4 -Name Job -MemberDefinition @'
[StructLayout(LayoutKind.Sequential)] struct BasicLimit { public long PerProcessUserTimeLimit, PerJobUserTimeLimit; public uint LimitFlags;
    public UIntPtr MinimumWorkingSetSize, MaximumWorkingSetSize; public uint ActiveProcessLimit; public UIntPtr Affinity; public uint PriorityClass, SchedulingClass; }
[StructLayout(LayoutKind.Sequential)] struct IoCounters { public ulong a, b, c, d, e, f; }
[StructLayout(LayoutKind.Sequential)] struct ExtendedLimit { public BasicLimit Basic; public IoCounters Io;
    public UIntPtr ProcessMemoryLimit, JobMemoryLimit, PeakProcessMemoryUsed, PeakJobMemoryUsed; }
[DllImport("kernel32.dll", CharSet = CharSet.Unicode)] static extern IntPtr CreateJobObject(IntPtr attributes, string name);
[DllImport("kernel32.dll")] static extern bool SetInformationJobObject(IntPtr job, int infoClass, ref ExtendedLimit info, int size);
[DllImport("kernel32.dll")] static extern bool AssignProcessToJobObject(IntPtr job, IntPtr process);
public static IntPtr Create() {
    IntPtr job = CreateJobObject(IntPtr.Zero, null);
    var info = new ExtendedLimit(); info.Basic.LimitFlags = 0x2000;   // JOB_OBJECT_LIMIT_KILL_ON_JOB_CLOSE
    if (!SetInformationJobObject(job, 9, ref info, Marshal.SizeOf(typeof(ExtendedLimit)))) throw new System.ComponentModel.Win32Exception();
    return job;
}
public static void Add(IntPtr job, IntPtr process) { if (!AssignProcessToJobObject(job, process)) throw new System.ComponentModel.Win32Exception(); }
'@
    }
    return [TQwen4.Job]::Create()
}

# A Python 3.10+ installation for the relay and helper scripts: the first `python` on PATH that is not inside a
# virtual environment (an app's private venv, such as Hermes Agent's, can come first on PATH and disappear when that
# app is removed) and not the Microsoft Store stub; the `py` launcher as a fallback.
function Find-Python {
    foreach ($c in @(Get-Command python -All -ErrorAction SilentlyContinue | Where-Object CommandType -eq "Application")) {
        $dir = Split-Path $c.Source -Parent
        if ($c.Source -like "*\WindowsApps\*") { continue }
        if ((Test-Path (Join-Path $dir "pyvenv.cfg")) -or (Test-Path (Join-Path (Split-Path $dir -Parent) "pyvenv.cfg"))) { continue }
        $v = & $c.Source -c "import sys; print('%d.%d' % sys.version_info[:2])" 2>$null
        if ($v -and [version]$v -ge [version]"3.10") { return $c.Source }
    }
    $py = Get-Command py -ErrorAction SilentlyContinue
    if ($py) {
        $exe = & $py.Source -3 -c "import sys; print(sys.executable)" 2>$null
        if ($exe -and (Test-Path $exe)) { return $exe }
    }
    throw "Python 3.10 or newer was not found: install it with: winget install Python.Python.3.14"
}

# PATH as Windows has it now (an install in this session added to it).
function Refresh-UserPath {
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "User") + ";" + [Environment]::GetEnvironmentVariable("Path", "Machine")
}

# Which version of the app settings connect.ps1 writes: an update that changes connect.ps1 changes this, and launch.ps1
# then connects the app again.
function Get-SetupVersion { return (Get-FileHash (Join-Path $PSScriptRoot "connect.ps1") -Algorithm SHA256).Hash.Substring(0, 12) }
