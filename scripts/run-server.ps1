# Start llama-server with T-Qwen4-35B-A3B on a 12 GB GPU.
# Examples:
#   .\run-server.ps1                          # 16k context, f16 KV cache
#   .\run-server.ps1 -Ctx 65536 -K q8_0 -V q8_0
#   .\run-server.ps1 -Ctx 98304 -K q8_0 -V q4_0 -Mtp
param(
    [int]$Ctx = 16384,
    [ValidateSet("f16","q8_0","q4_0")][string]$K = "f16",
    [ValidateSet("f16","q8_0","q4_0")][string]$V = "f16",
    [int]$Ubatch = 512,
    [int]$Port = 8071,
    [switch]$Mtp                                  # optional draft head (speculative decoding)
)
$root   = Split-Path $PSScriptRoot -Parent
$bin    = Join-Path $root "llama.cpp\build\bin\llama-server.exe"
$models = Join-Path $root "models"
. (Join-Path $PSScriptRoot "common.ps1"); Use-Cuda | Out-Null

$cmdArgs = @(
    "-m",   "$models\T-Qwen4-35B-A3B-00001-of-00002.gguf",
    "--ple","$models\T-Qwen4-35B-A3B-00002-of-00002.gguf",
    "-ot",  "per_layer_token_embd=CPU",
    "-ngl", "99", "-fa", "on",
    "-c",   "$Ctx", "-np", "1", "-ub", "$Ubatch",
    "-ctk", $K, "-ctv", $V,
    "--jinja", "--temp", "1.0", "--top-p", "0.95", "--top-k", "20", "--min-p", "0",
    "--host", "127.0.0.1", "--port", "$Port"
)
if ($Mtp) { $cmdArgs += @("--spec-type", "draft-mtp", "--spec-draft-n-max", "1") }
& $bin @cmdArgs
