# Build TernaryNet's llama.cpp fork (llama-server, llama-bench) with CUDA on Windows.
# Requires: Git, Visual Studio 2022+ with the C++ workload, CUDA Toolkit 12.8+.
param(
    [string]$Tag = "t-qwen4-v1-086ac61",
    [string]$CudaArch = "native",   # the GPU in this PC; or e.g. "86;89;120" to build for several
    [int]$Jobs = 0                  # 0 = ninja default
)
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
$src  = Join-Path $root "llama.cpp"

if (-not (Test-Path $src)) {
    git clone --depth 1 --branch $Tag https://github.com/TernaryNet/llama.cpp.git $src
}

# Load the MSVC x64 environment (VS 2022 first: CUDA's host-compiler support lags new VS releases)
$vswhere = "${env:ProgramFiles(x86)}\Microsoft Visual Studio\Installer\vswhere.exe"
$vs = & $vswhere -products * -version "[17.0,18.0)" -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath | Select-Object -First 1
if (-not $vs) { $vs = & $vswhere -latest -products * -requires Microsoft.VisualStudio.Component.VC.Tools.x86.x64 -property installationPath }
if (-not $vs) { throw "Visual Studio with the C++ workload was not found." }
$env:PATH = "$(Split-Path $vswhere);$env:PATH"   # vcvars64.bat calls vswhere itself
$envLines = cmd /c "`"$vs\VC\Auxiliary\Build\vcvars64.bat`" >nul 2>nul && set"
if ($LASTEXITCODE) { throw "vcvars64.bat failed" }
foreach ($l in $envLines) { if ($l -match '^([^=]+)=(.*)$') { Set-Item "env:$($Matches[1])" $Matches[2] } }

if (-not $env:CUDA_PATH) {
    $env:CUDA_PATH = (Get-ChildItem "C:\Program Files\NVIDIA GPU Computing Toolkit\CUDA" | Sort-Object Name -Descending | Select-Object -First 1).FullName
}
$env:PATH = "$env:CUDA_PATH\bin;$env:PATH"
Write-Host "VS:   $vs"
Write-Host "CUDA: $env:CUDA_PATH"

# Windows PowerShell 5.1 turns native stderr (e.g. CMake warnings) into errors; rely on exit codes instead
$ErrorActionPreference = "Continue"
$build = Join-Path $src "build"
cmake -S $src -B $build -G Ninja `
    -DCMAKE_BUILD_TYPE=Release `
    -DGGML_CUDA=ON `
    -DCMAKE_CUDA_ARCHITECTURES="$CudaArch" `
    -DLLAMA_OPENSSL=OFF
if ($LASTEXITCODE) { throw "cmake configure failed" }

$jobArgs = @(); if ($Jobs -gt 0) { $jobArgs = @("-j", $Jobs) }
ninja -C $build @jobArgs llama-server llama-bench llama-cli
if ($LASTEXITCODE) { throw "build failed" }
# A build for other GPUs is meant to be copied to other PCs: put the CUDA runtime next to the program, so those PCs
# need only the NVIDIA driver (CUDA 13: driver 580 or newer), not the toolkit.
if ($CudaArch -ne "native") {
    $dir = if (Test-Path "$env:CUDA_PATH\bin\x64") { "$env:CUDA_PATH\bin\x64" } else { "$env:CUDA_PATH\bin" }   # CUDA 13 / 12
    $rt = Get-ChildItem "$dir\*" -Include cudart64_*.dll, cublas64_*.dll, cublasLt64_*.dll
    $rt | Copy-Item -Destination "$build\bin" -Force
    Write-Host "Copied the CUDA runtime ($($rt.Name -join ', ')) into $build\bin"
}
Write-Host "Built: $build\bin"
