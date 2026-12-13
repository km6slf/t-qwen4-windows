# Desktop shortcut "OpenCode + T-Qwen4": the same as `t-qwen4-windows launch opencode` (scripts\launch.ps1), opening
# OpenCode in your home folder: frees the GPU, starts the model in its own window, sets OpenCode up if needed, opens it.
param(
    [string]$Project = $HOME,          # folder OpenCode opens in
    [string]$StrataProfile = ""        # a Strata runtime profile to stop first, if you use Strata
)
& (Join-Path $PSScriptRoot "launch.ps1") opencode -Project $Project -StrataProfile $StrataProfile
