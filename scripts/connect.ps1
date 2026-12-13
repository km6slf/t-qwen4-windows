# Connect an app to T-Qwen4: OpenCode, Hermes Agent or OpenClaw.
#
#   .\connect.ps1                      list the apps: installed version, tested version, where it runs from
#   .\connect.ps1 opencode             set up one app (or: hermes, openclaw, all)
#   .\connect.ps1 all -Install         also install each app (or switch it to the tested version)
#
# For each app it
#   1. finds an existing install (version, how it was installed, a second copy earlier on PATH) and leaves it
#      alone unless -Install is given; installs a missing app (after asking) from its official source, pinned to
#      the version tested with T-Qwen4 (-Latest takes the newest instead), and makes sure the command is on PATH
#   2. reads the running server's context and writes the app's settings for it, merged into the app's own config
#      (its other providers, models and MCP servers stay; a backup is made first; nothing is written if nothing
#      would change). The app compacts its conversation at 60% of the context, before the relay drafts its
#      handoff at 73%, so the relay only steps in if a single turn jumps past both.
#   3. copies OpenCode's local MCP servers (the browser bridge, KeePass) into Hermes and OpenClaw
#   4. checks the server: one prompt and one tool call, the way the apps send them
#   5. prints the next steps.
# An app whose default model is something else is asked before T-Qwen4 becomes its default (-MakeDefault /
# -KeepDefault answer it up front). Kept: OpenCode and OpenClaw list T-Qwen4 next to it; Hermes gets a separate
# 'tqwen4' profile (hermes -p tqwen4).
param(
    [Parameter(Position = 0)][string[]]$App = @(),
    [switch]$Install,                 # install a missing app without asking, or switch an installed one to the tested version
    [switch]$Latest,                  # with an install: the newest release instead of the tested one
    [switch]$MakeDefault,             # make T-Qwen4 the app's default model without asking
    [switch]$KeepDefault,             # keep the app's default model (T-Qwen4 is added next to it)
    [switch]$NoMcp,                   # do not copy OpenCode's MCP servers into Hermes / OpenClaw
    [switch]$NoCheck,                 # skip the server check
    [switch]$DryRun,                  # show what would change; install and write nothing
    [string]$Url = "http://127.0.0.1:8070",
    [int]$Ctx = 0                     # the context to configure for when the server is not running (normally read from it)
)
$ErrorActionPreference = "Stop"
$root = Split-Path $PSScriptRoot -Parent
. (Join-Path $PSScriptRoot "common.ps1")
$Model = "t-qwen4-35b-a3b"            # the name the apps send; llama-server serves whatever name it gets
$Provider = "tqwen4"
$Key = "tqwen4-local"                 # placeholder: the relay checks no key (it only listens on 127.0.0.1)

# The tested versions. Raise one only after `connect.ps1 <app>` and a real task worked with the new version.
$Apps = [ordered]@{
    opencode = @{ Title = "OpenCode";     Cmd = "opencode"; Tested = "2.5.1";      Npm = "@opencode/cli"; Old = "opencode-ai" }
    hermes   = @{ Title = "Hermes Agent"; Cmd = "hermes";   Tested = "2026.9.24";  Tag = "v2026.9.24" }
    openclaw = @{ Title = "OpenClaw";     Cmd = "openclaw"; Tested = "2026.10.35"; Npm = "openclaw" }   # the extended-stable line
}

$script:Next = New-Object System.Collections.Generic.List[string]
$script:Done = @()                   # apps whose settings were written this run
$script:RunCmd = @{}                 # the command that runs each of them
$script:Fresh = @()                  # apps this run installed: their default model is a placeholder (Hermes ships one)
function Say([string]$m)  { Write-Host $m }
function Good([string]$m) { Write-Host "  [ok] $m" -ForegroundColor Green }
function Warn([string]$m) { Write-Host "  [!]  $m" -ForegroundColor Yellow }
function Bad([string]$m)  { Write-Host "  [x]  $m" -ForegroundColor Red }
function AddNext([string]$m) { if (-not $script:Next.Contains($m)) { $script:Next.Add($m) } }
function Ask([string]$q, [bool]$default) {
    if ($DryRun) { return $default }
    if ([Console]::IsInputRedirected) { return $default }     # a script or a pipe: take the safe answer
    $a = Read-Host ("  $q " + $(if ($default) { "[Y/n]" } else { "[y/N]" }))
    if (-not $a) { return $default }
    return $a.Trim() -match '^(y|yes)$'
}
# Run a program and return its output as one string (stderr included), without PowerShell 5.1 turning stderr
# lines into errors. Arguments are passed as given.
function Run([string]$exe, [string[]]$argv) {
    $old = $ErrorActionPreference; $ErrorActionPreference = "Continue"
    try { $out = & $exe @argv 2>&1 | ForEach-Object { "$_" } } finally { $ErrorActionPreference = $old }
    return [pscustomobject]@{ Code = $LASTEXITCODE; Text = (@($out) -join "`n") }
}
function Refresh-Path {
    $env:Path = [Environment]::GetEnvironmentVariable("Path", "User") + ";" + [Environment]::GetEnvironmentVariable("Path", "Machine")
}
function Add-UserPath([string]$dir) {
    $user = [Environment]::GetEnvironmentVariable("Path", "User")
    if (($user -split ';') -contains $dir) { return }
    [Environment]::SetEnvironmentVariable("Path", ($user.TrimEnd(';') + ";" + $dir), "User")
    Refresh-Path
    Good "Added $dir to your PATH (new terminals pick it up)."
}
function Version-Of([string]$text) {
    if ($text -match '\((\d{4}\.\d+\.\d+(?:\.\d+)?)\)') { return $Matches[1] }       # Hermes Agent v0.21.5 (2026.9.24)
    if ($text -match '(\d{4}\.\d+\.\d+(?:\.\d+)?)') { return $Matches[1] }           # OpenClaw 2026.10.35 (eff307f)
    if ($text -match 'v?(\d+\.\d+\.\d+)') { return $Matches[1] }                      # opencode v2.5.1
    return $null
}

# ------------------------------------------------------------------------------------------- what is installed
$script:NpmPrefix = $null
function Get-NpmPrefix {
    if ($null -eq $script:NpmPrefix) {
        $script:NpmPrefix = ""
        if (Get-Command npm -ErrorAction SilentlyContinue) { $script:NpmPrefix = (Run "npm" @("prefix", "-g")).Text.Trim() }
    }
    return $script:NpmPrefix
}
function Get-Install([string]$id) {
    $a = $Apps[$id]
    $found = @(Get-Command $a.Cmd -All -ErrorAction SilentlyContinue | Where-Object { $_.CommandType -in "Application", "ExternalScript" })
    $dirs = @($found | ForEach-Object { Split-Path $_.Source -Parent } | Select-Object -Unique)
    # one install can put more than one folder on PATH (Hermes: hermes\bin and hermes\hermes-agent\venv\Scripts)
    $installs = @($dirs | ForEach-Object { if ($_ -match '^(.*?\\hermes)\\') { $Matches[1] } else { $_ } } | Select-Object -Unique)
    if (-not $dirs) { return [pscustomobject]@{ Id = $id; Installed = $false; Dirs = @() } }
    $v = Run $a.Cmd @("--version")
    $ver = Version-Of $v.Text
    $prefix = Get-NpmPrefix
    $how = "other"
    if ($prefix -and $dirs[0] -ieq $prefix) {
        $how = "npm"
        if ($id -eq "opencode" -and (Test-Path (Join-Path $prefix "node_modules\$($a.Old)")) -and
            -not (Test-Path (Join-Path $prefix "node_modules\$($a.Npm)"))) { $how = "npm-old" }
    } elseif ($id -eq "hermes" -and $dirs[0] -like "*\hermes*") { $how = "hermes-installer" }
    return [pscustomobject]@{ Id = $id; Installed = $true; Version = $ver; Dirs = $dirs; Installs = $installs; How = $how; Raw = $v.Text }
}

function Show-List {
    Say ("{0,-10} {1,-14} {2,-12} {3}" -f "App", "Installed", "Tested", "Runs from")
    foreach ($id in $Apps.Keys) {
        $i = Get-Install $id
        $inst = if ($i.Installed) { $(if ($i.Version) { $i.Version } else { "yes" }) } else { "-" }
        $from = if ($i.Installed) { $i.Dirs[0] + $(if ($i.Installs.Count -gt 1) { "  (+$($i.Installs.Count - 1) more installed)" } else { "" }) } else { "" }
        Say ("{0,-10} {1,-14} {2,-12} {3}" -f $id, $inst, $Apps[$id].Tested, $from)
    }
    Say ""
    Say "Launch one:   t-qwen4-windows launch hermes     (sets it up on first use; or opencode, openclaw)"
    Say "Set one up:   t-qwen4-windows connect openclaw  (or .\scripts\connect.ps1; all = every app; -Install to install too)"
}

# ------------------------------------------------------------------------------------------- installing
function Test-Node([string]$id) {
    $n = Get-Command node -ErrorAction SilentlyContinue
    if (-not $n) {
        Bad "Node.js is not installed. $($Apps[$id].Title) needs it."
        AddNext "Install Node.js 24 LTS or newer: winget install OpenJS.NodeJS.LTS   (then open a new terminal and run this again)"
        return $false
    }
    $v = [version]((Run "node" @("--version")).Text.Trim().TrimStart('v'))
    # OpenClaw: Node 24.16+ (not 25) or 26.1+; older Node makes npm install an empty placeholder package
    if ($id -eq "openclaw" -and -not (($v.Major -eq 24 -and $v.Minor -ge 16) -or ($v.Major -eq 26 -and $v.Minor -ge 1) -or $v.Major -ge 27)) {
        Bad "OpenClaw needs Node.js 24.16+ or 26.1+; this PC has $v."
        AddNext "Update Node.js: winget upgrade OpenJS.NodeJS.LTS   (then open a new terminal and run this again)"
        return $false
    }
    return $true
}

function Install-App([string]$id, $have) {
    $a = $Apps[$id]
    $want = if ($Latest) { "latest" } else { $a.Tested }
    if ($DryRun) {
        Say "  Would install $($a.Title) $want, then write its settings."
        return [bool]$have.Installed               # nothing installed in a dry run: a missing app has no settings to preview
    }
    if ($a.Npm) {
        if (-not (Test-Node $id)) { return $false }
        if ($have.Installed -and $have.How -eq "other") {
            Warn "$($a.Title) at $($have.Dirs[0]) was not installed with npm; the npm copy is installed next to it."
        }
        if ($have.How -eq "npm-old") {
            Say "  Removing the old OpenCode 1.x package ($($a.Old)), which uses the same command name ..."
            Run "npm" @("uninstall", "-g", $a.Old) | Out-Null
        }
        Say "  npm install -g $($a.Npm)@$want ..."
        $r = Run "npm" @("install", "-g", "$($a.Npm)@$want", "--no-audit", "--no-fund")
        if ($r.Code -ne 0) { Bad "npm could not install $($a.Npm)@${want}:"; Say $r.Text; return $false }
        $prefix = Get-NpmPrefix
        if ($prefix) { Add-UserPath $prefix }
    } else {
        # Hermes: its official Windows installer (uv-managed Python, puts `hermes` on the user PATH), at the tested tag
        $ref = if ($Latest) { "main" } else { $a.Tag }
        $src = "https://raw.githubusercontent.com/NousResearch/hermes-agent/$ref/scripts/install.ps1"
        $tmp = Join-Path $env:TEMP "hermes-install-$ref.ps1"
        Say "  Downloading the Hermes installer ($ref) ..."
        Invoke-WebRequest -UseBasicParsing $src -OutFile $tmp
        $argv = @("-NoProfile", "-ExecutionPolicy", "Bypass", "-File", $tmp, "-SkipSetup", "-NonInteractive")
        if (-not $Latest) { $argv += @("-Tag", $a.Tag) }
        Say "  Running it (this can take a few minutes) ..."
        $p = Start-Process powershell -ArgumentList $argv -NoNewWindow -Wait -PassThru
        if ($p.ExitCode -ne 0) { Bad "The Hermes installer failed (exit $($p.ExitCode))."; return $false }
    }
    Refresh-Path
    $now = Get-Install $id
    if (-not $now.Installed) {
        Bad "$($a.Title) was installed but '$($a.Cmd)' is not on PATH yet."
        AddNext "Open a new terminal (PATH changed) and run: .\scripts\connect.ps1 $id"
        return $false
    }
    Good "$($a.Title) $($now.Version) installed ($($now.Dirs[0]))."
    if (-not $have.Installed) { $script:Fresh += $id }
    if (-not $Latest -and $now.Version -ne $a.Tested) {
        Warn "It reports version $($now.Version), not $($a.Tested): the installer kept a newer install. Settings are written anyway."
    }
    return $true
}

# Returns $true when the app is there to configure.
function Ensure-App([string]$id) {
    $a = $Apps[$id]
    $have = Get-Install $id
    if ($have.Installed) {
        Say "  Found $($a.Title) $($have.Version) at $($have.Dirs[0])"
        if ($have.Installs.Count -gt 1) {
            Warn "More than one '$($a.Cmd)' is installed: $($have.Installs -join '; '). The first on PATH runs; settings are shared."
        }
        if ($id -eq "opencode" -and $have.Version -and ([version]$have.Version).Major -lt 2) {
            Bad "OpenCode $($have.Version) is the old 1.x line, which uses a different settings format."
            if ($Install -or (Ask "Replace it with OpenCode $($a.Tested)?" $false)) { return (Install-App $id $have) }
            AddNext "Upgrade OpenCode, then connect it: .\scripts\connect.ps1 opencode -Install"
            return $false
        }
        if ($have.Version -eq $a.Tested) { Good "That is the tested version." ; return $true }
        if ($Install) { return (Install-App $id $have) }
        Warn "Tested with $($a.Tested); $($have.Version) is left as it is (add -Install to switch to $($a.Tested))."
        return $true
    }
    Say "  $($a.Title) is not installed."
    if ($Install -or (Ask "Install $($a.Title) $(if ($Latest) { 'latest' } else { $a.Tested }) now?" $true)) { return (Install-App $id $have) }
    AddNext "Install $($a.Title) when you want it: .\scripts\connect.ps1 $id -Install"
    return $false
}

# ------------------------------------------------------------------------------------------- the server
function Get-Server {
    $s = [pscustomobject]@{ Running = $false; Relay = $false; Ctx = $Ctx }
    try {
        $p = Invoke-RestMethod -TimeoutSec 3 "$Url/props"
        $s.Running = $true
        if ($Ctx -le 0) { $s.Ctx = [int]$p.default_generation_settings.n_ctx }
    } catch {}
    try { Invoke-RestMethod -TimeoutSec 3 "$Url/relay/status" | Out-Null; $s.Relay = $true } catch {}
    return $s
}

function Test-Server {
    $base = $Url.TrimEnd('/') + "/v1/chat/completions"
    $ok = $true
    try {
        $body = @{ model = $Model; max_tokens = 64; reasoning_effort = "none"
                   messages = @(@{ role = "user"; content = "Reply with exactly one word: pong" }) } | ConvertTo-Json -Depth 6
        $r = Invoke-RestMethod -Method Post -Uri $base -ContentType "application/json" -Body $body -TimeoutSec 240
        $text = "$($r.choices[0].message.content)".Trim()
        if ($text -match 'pong') { Good "Prompt: it answered '$text'." } else { Bad "Prompt: it answered '$text', not 'pong'."; $ok = $false }
    } catch { Bad "Prompt: $($_.Exception.Message)"; $ok = $false }
    try {
        $tool = @{ type = "function"; function = @{ name = "get_weather"; description = "Weather of a city"
                   parameters = @{ type = "object"; properties = @{ city = @{ type = "string" } }; required = @("city") } } }
        $body = @{ model = $Model; max_tokens = 1536; tools = @($tool); tool_choice = "auto"
                   messages = @(@{ role = "user"; content = "What is the weather in Paris? Use the get_weather tool." }) } | ConvertTo-Json -Depth 10
        $r = Invoke-RestMethod -Method Post -Uri $base -ContentType "application/json" -Body $body -TimeoutSec 240
        $call = @($r.choices[0].message.tool_calls)[0]
        if ($call -and $call.function.name -eq "get_weather" -and $call.function.arguments -match 'Paris') {
            Good "Tool call: get_weather $($call.function.arguments)"
        } else { Bad "Tool call: the model did not call get_weather for Paris."; $ok = $false }
    } catch { Bad "Tool call: $($_.Exception.Message)"; $ok = $false }
    return $ok
}

# ------------------------------------------------------------------------------------------- settings
function Get-OpenCodeConfigPath {
    $cfg = if ($env:XDG_CONFIG_HOME) { $env:XDG_CONFIG_HOME } else { Join-Path $HOME ".config" }
    return Join-Path $cfg "opencode\opencode.json"
}
function Read-Json([string]$path) {
    if (-not (Test-Path $path)) { return $null }
    try { return (Get-Content -Raw -Encoding UTF8 $path | ConvertFrom-Json) } catch { return "invalid" }
}

# OpenCode's local (stdio) MCP servers: the browser bridge and anything else set up there.
function Get-McpServers {
    $j = Read-Json (Get-OpenCodeConfigPath)
    if (-not $j -or $j -eq "invalid" -or -not $j.mcp) { return @() }
    $set = if ($j.mcp.servers) { $j.mcp.servers } else { $j.mcp }
    $out = @()
    foreach ($p in $set.PSObject.Properties) {
        $s = $p.Value
        if ($s -isnot [pscustomobject] -or $s.type -ne "local" -or -not $s.command -or $s.enabled -eq $false) { continue }
        $cmd = @($s.command)
        $env = @{}
        if ($s.environment) { foreach ($e in $s.environment.PSObject.Properties) { $env[$e.Name] = "$($e.Value)" } }
        $out += [pscustomobject]@{ Name = $p.Name; Command = $cmd[0]; Args = @($cmd | Select-Object -Skip 1); Env = $env }
    }
    return $out
}

function Decide-Default([string]$id, [string]$title, [string]$current) {
    if (-not $current -or $current -match 't-qwen4' -or $script:Fresh -contains $id) { return $true }
    if ($MakeDefault) { return $true }
    if ($KeepDefault) { return $false }
    return (Ask "$title's default model is '$current'. Make T-Qwen4 the default instead?" $false)
}

function Merge-Json([string]$target, $patch) {
    $tmp = [IO.Path]::GetTempFileName()
    $patch | ConvertTo-Json -Depth 30 | Out-File -Encoding utf8 $tmp
    $argv = @((Join-Path $PSScriptRoot "json-merge.py"), $target, $tmp)
    if ($DryRun) { $argv += "--dry-run" }
    $r = Run (Find-Python) $argv
    Remove-Item $tmp -ErrorAction SilentlyContinue
    try { return ($r.Text.Split("`n")[-1] | ConvertFrom-Json) } catch { return [pscustomobject]@{ action = "failed"; error = $r.Text } }
}
# After an app's own tool rewrote its config: a backup of a file that came out the same is removed again.
function Report-Backup([string]$cfg, [string]$bak) {
    if ($bak -and (Test-Path $bak) -and (Get-FileHash $cfg).Hash -eq (Get-FileHash $bak).Hash) {
        Remove-Item $bak; Good "Settings already up to date: $cfg"; return
    }
    Good ("Wrote {0}{1}" -f $cfg, $(if ($bak) { " (backup: $(Split-Path $bak -Leaf))" } else { "" }))
}
function Report-Write($r) {
    switch -Wildcard ($r.action) {
        "unchanged" { Good "Settings already up to date: $($r.path)" }
        "would_*"   { Say  "  Would write $($r.path) ($($r.action -replace 'would_', ''))" }
        "refused"   { Bad  "Not changed: $($r.path) is $($r.error)" }
        "failed"    { Bad  "Could not write the settings: $($r.error)" }
        default     { Good ("Wrote {0}{1}" -f $r.path, $(if ($r.backup) { " (backup: $(Split-Path $r.backup -Leaf))" } else { "" })) }
    }
}

function Connect-OpenCode($srv, $plan) {
    $path = Get-OpenCodeConfigPath
    if (-not (Test-Path $path) -and (Test-Path ([IO.Path]::ChangeExtension($path, ".jsonc")))) {
        Bad "Your OpenCode settings are in opencode.jsonc (with comments), which this script does not rewrite."
        AddNext "Add the T-Qwen4 provider from README.md (OpenCode section) to opencode.jsonc by hand."
        return
    }
    $j = Read-Json $path
    if ($j -eq "invalid") { Bad "$path is not valid JSON; fix it first, then run this again."; return }
    $buffer = if ($j -and $j.compaction -and $j.compaction.buffer -is [int64] -or $j.compaction.buffer -is [int]) { [int]$j.compaction.buffer } else { $null }
    $patch = [ordered]@{ '$schema' = "https://opencode.ai/config.json"; update = "disable" }
    if (-not $buffer) { $buffer = 8192; $patch.compaction = @{ auto = $true; buffer = $buffer } }
    # OpenCode compacts at min(input, context) - buffer: the input limit puts that at the planned 60%
    $inputLimit = [math]::Min($plan.Ctx, $plan.CompactAt + $buffer)
    $patch.providers = @{ $Provider = [ordered]@{
        package  = "@opencode/ai/providers/openai-compatible"
        name     = "T-Qwen4 ternary (local)"
        settings = @{ baseURL = "$($Url.TrimEnd('/'))/v1"; apiKey = $Key }
        models   = @{ $Model = [ordered]@{
            name          = "T-Qwen4-35B-A3B ternary (llama.cpp + relay)"
            type          = "chat"
            capabilities  = @{ tools = $true; input = @("text"); output = @("text")
                               reasoning = @{ supported = $true; effort = @("low", "medium", "high"); toggle = $true } }
            compatibility = @{ reasoningField = "reasoning_content" }
            variants      = @(@{ id = "low"; settings = @{ reasoningEffort = "low" }; body = @{ reasoning_budget_tokens = 2048 } },
                              @{ id = "none"; body = @{ reasoning_effort = "none" } },
                              @{ id = "budget"; body = @{ reasoning_budget_tokens = 4096 } })
            limit         = @{ context = $plan.Ctx; input = $inputLimit; output = $plan.Output } } } } }
    $current = if ($j -and $j.model) { "$($j.model)" } else { "" }
    if (Decide-Default "opencode" "OpenCode" $current) { $patch.model = "$Provider/$Model" }
    else { AddNext "OpenCode: T-Qwen4 is in the model list; pick it with /models (your default stays '$current')." }
    $w = Merge-Json $path $patch
    Report-Write $w
    $changed = $w.action -in "merged", "created"
    $windows = @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -notmatch '\bserve\b' })
    $service = @(Get-CimInstance Win32_Process -Filter "Name='opencode.exe'" -ErrorAction SilentlyContinue | Where-Object { $_.CommandLine -match '\bserve\b' })
    if ($windows -and $changed) { AddNext "OpenCode is open: quit every OpenCode window, then run 'opencode service restart' so it reads the new settings." }
    elseif ($service -and $changed) {
        # no window open: the background service can restart without cutting anyone off. Start-Process (its own
        # hidden console), not &: the new service would inherit this script's output and keep a caller's pipe open.
        Start-Process "opencode" -ArgumentList @("service", "restart") -WindowStyle Hidden -Wait
        Good "Restarted OpenCode's background service, so it uses the new settings."
    }
    if (-not (Get-McpServers | Where-Object { $_.Command -match 'node' -and ($_.Args -join ' ') -match 'local-browser-agent|cli\.js' })) {
        AddNext "OpenCode has no browser tools yet: install the nanobrowser bridge (local-browser-agent), then run this again to copy it to Hermes and OpenClaw."
    }
    $script:RunCmd["opencode"] = "opencode"
    AddNext "OpenCode: open a terminal in your project folder and run: opencode"
}

# Hermes keeps its settings in YAML with comments; `hermes config set` edits them in place and keeps the rest.
function Hermes-Set([string[]]$prefix, [string]$key, [string]$value) {
    if ($DryRun) { Say "    hermes $($prefix -join ' ') config set $key $value"; return $true }
    $r = Run "hermes" ($prefix + @("config", "set", $key, $value))
    if ($r.Code -ne 0) { Bad "hermes config set $key failed: $($r.Text)"; return $false }
    return $true
}
function Yaml-Quote([string]$s) { return "'" + ($s -replace "'", "''") + "'" }   # single-quoted YAML: safe through PowerShell 5.1

function Connect-Hermes($srv, $plan) {
    $current = (Run "hermes" @("config", "get", "model.default")).Text.Trim().Split("`n")[-1].Trim().Trim('"')
    if ($current -match '^(none|null|not set)$' -or $current -match 'not found|error') { $current = "" }
    $prefix = @()
    if (Decide-Default "hermes" "Hermes" $current) {
        $runCmd = "hermes"
    } else {
        $profiles = (Run "hermes" @("profile", "list")).Text
        if ($profiles -notmatch '\btqwen4\b') {
            if ($DryRun) { Say "  Would create the Hermes profile 'tqwen4'." }
            else {
                $r = Run "hermes" @("profile", "create", "tqwen4", "--no-alias", "--description", "T-Qwen4 on this PC (llama.cpp + relay)")
                if ($r.Code -ne 0) { Bad "Could not create the Hermes profile 'tqwen4': $($r.Text)"; return }
                Good "Created the Hermes profile 'tqwen4' (your default profile is unchanged)."
            }
        }
        $prefix = @("-p", "tqwen4"); $runCmd = "hermes -p tqwen4"
    }
    $cfg = (Run "hermes" ($prefix + @("config", "path"))).Text.Trim().Split("`n")[-1].Trim()
    if ((Test-Path $cfg) -and -not $DryRun) {
        $bak = "$cfg.tqwen4-bak-" + (Get-Date -Format "yyyyMMdd-HHmmss"); Copy-Item $cfg $bak
    }
    # provider lmstudio + an explicit context_length: Hermes refuses a window under 64K from any other local provider
    $ok = $true
    $ok = $ok -and (Hermes-Set $prefix "model.default" $Model)
    $ok = $ok -and (Hermes-Set $prefix "model.provider" "lmstudio")
    $ok = $ok -and (Hermes-Set $prefix "model.base_url" "$($Url.TrimEnd('/'))/v1")
    $ok = $ok -and (Hermes-Set $prefix "model.context_length" "$($plan.Ctx)")
    $ok = $ok -and (Hermes-Set $prefix "compression.enabled" "true")
    $ok = $ok -and (Hermes-Set $prefix "compression.threshold_tokens" "$($plan.CompactAt)")
    $ok = $ok -and (Hermes-Set $prefix "auxiliary.compression.context_length" "65536")
    if (-not $NoMcp) {
        foreach ($m in (Get-McpServers)) {
            $ok = $ok -and (Hermes-Set $prefix "mcp_servers.$($m.Name).command" $m.Command)
            $ok = $ok -and (Hermes-Set $prefix "mcp_servers.$($m.Name).args" ("[" + (($m.Args | ForEach-Object { Yaml-Quote $_ }) -join ", ") + "]"))
            if ($m.Env.Count) {
                $pairs = ($m.Env.GetEnumerator() | ForEach-Object { (Yaml-Quote $_.Key) + ": " + (Yaml-Quote $_.Value) }) -join ", "
                $ok = $ok -and (Hermes-Set $prefix "mcp_servers.$($m.Name).env" "{$pairs}")
            }
            if ($ok -and -not $DryRun) { Good "MCP server '$($m.Name)' (from OpenCode)." }
        }
    }
    if ($ok -and -not $DryRun) { Report-Backup $cfg $bak }
    if ($plan.Ctx -lt 65536) { Warn "Hermes is built for 64K+ context; at $([int]($plan.Ctx / 1024))K it works through the lmstudio setting above, with about 19K left for the conversation." }
    if (-not $ok) { return }
    $script:RunCmd["hermes"] = $runCmd
    AddNext "Hermes: run '$runCmd' in a terminal (a running Hermes needs a restart to read the new settings)."
}

function Connect-OpenClaw($srv, $plan) {
    $cfg = (Run "openclaw" @("config", "file")).Text.Trim().Split("`n")[-1].Trim()
    $current = (Run "openclaw" @("config", "get", "agents.defaults.model.primary")).Text.Trim().Split("`n")[-1].Trim().Trim('"')
    if ($current -match 'not found|undefined|no value|error|^null$') { $current = "" }
    $patch = [ordered]@{
        models = @{ mode = "merge"; providers = @{ $Provider = [ordered]@{
            baseUrl = "$($Url.TrimEnd('/'))/v1"; apiKey = $Key; api = "openai-completions"
            # OpenClaw's own token count runs 10-30% above the server's: contextTokens keeps it under the window
            models = @(@{ id = $Model; name = "T-Qwen4-35B-A3B (local)"; contextWindow = $plan.Ctx; contextTokens = [int]($plan.Ctx * 0.71)
                          maxTokens = $plan.Output; reasoning = $true; input = @("text"); cost = @{ input = 0; output = 0; cacheRead = 0; cacheWrite = 0 } }) } } }
        agents = @{ defaults = @{ compaction = @{ enabled = $true; notifyUser = $true; keepRecentTokens = 4000 } } }
        update = @{ checkOnStart = $false }
    }
    if (Decide-Default "openclaw" "OpenClaw" $current) { $patch.agents.defaults.model = @{ primary = "$Provider/$Model" } }
    else { AddNext "OpenClaw: your default stays '$current'; T-Qwen4 is listed as $Provider/$Model (openclaw models list)." }
    if (-not $NoMcp) {
        $servers = @{}
        foreach ($m in (Get-McpServers)) {
            $s = [ordered]@{ command = $m.Command; args = @($m.Args) }
            if ($m.Env.Count) { $s.env = $m.Env }
            $servers[$m.Name] = $s
        }
        if ($servers.Count) { $patch.mcp = @{ servers = $servers } }
    }
    $tmp = Join-Path $env:TEMP "openclaw-tqwen4-patch.json"
    $patch | ConvertTo-Json -Depth 30 | Out-File -Encoding utf8 $tmp
    if ((Test-Path $cfg) -and -not $DryRun) { $bak = "$cfg.tqwen4-bak-" + (Get-Date -Format "yyyyMMdd-HHmmss"); Copy-Item $cfg $bak }
    $argv = @("config", "patch", "--file", $tmp); if ($DryRun) { $argv += "--dry-run" }
    $r = Run "openclaw" $argv
    Remove-Item $tmp -ErrorAction SilentlyContinue
    if ($r.Code -ne 0) { Bad "openclaw config patch failed:"; Say $r.Text; return }
    if ($DryRun) { Say "  $($r.Text.Split("`n")[-1])"; return }
    Report-Backup $cfg $bak
    if ($patch.mcp) { foreach ($n in $patch.mcp.servers.Keys) { Good "MCP server '$n' (from OpenCode)." } }
    $script:RunCmd["openclaw"] = "openclaw tui --local"
    AddNext "OpenClaw: run 'openclaw tui --local' (or one task: openclaw agent --local -m `"your task`"); 'openclaw doctor' checks the install."
}

# ------------------------------------------------------------------------------------------- main
if (-not $App) { Show-List; return }
$ids = @()
foreach ($a in $App) {
    $k = $a.ToLower()
    if ($k -eq "all") { $ids += $Apps.Keys; continue }
    if ($k -eq "hermes-agent") { $k = "hermes" }
    if (-not $Apps.Contains($k)) { throw "There is no app called '$a'. Apps: $($Apps.Keys -join ', '), all." }
    $ids += $k
}
$ids = @($ids | Select-Object -Unique)
if ($MakeDefault -and $KeepDefault) { throw "-MakeDefault and -KeepDefault contradict each other; pick one." }
# the t-qwen4-windows command (bin\t-qwen4-windows.cmd) on PATH, so launch / update / status work from any terminal
if (-not $DryRun) {
    $bin = Join-Path $root "bin"
    if ((Test-Path (Join-Path $bin "t-qwen4-windows.cmd")) -and -not (([Environment]::GetEnvironmentVariable("Path", "User") -split ';') -contains $bin)) {
        Add-UserPath $bin
        AddNext "New terminals have the t-qwen4-windows command: t-qwen4-windows launch opencode   (or hermes, openclaw; t-qwen4-windows help lists the rest)"
    }
}

$srv = Get-Server
if ($srv.Running) {
    Say "T-Qwen4 is running at $Url (context $('{0:N0}' -f $srv.Ctx) tokens)."
    if (-not $srv.Relay) { Warn "$Url answers but is not the relay: point apps at the relay (start.ps1 prints its address)." }
} elseif ($Ctx -gt 0) {
    Warn "T-Qwen4 is not running; configuring for the context you gave ($Ctx)."
} else {
    Warn "T-Qwen4 is not running, so its context is unknown: apps are installed, but their settings are written once it runs."
}
$plan = $null
if ($srv.Ctx -gt 0) {
    $plan = [pscustomobject]@{ Ctx = $srv.Ctx; CompactAt = [int]($srv.Ctx * 0.60)
                               Output = [int][math]::Max(4096, [math]::Min(16384, [math]::Floor($srv.Ctx / 8))) }
}

foreach ($id in $ids) {
    Say ""
    Say "== $($Apps[$id].Title)"
    if (-not (Ensure-App $id)) { continue }
    if (-not $plan) { AddNext "Start T-Qwen4 (the 'OpenCode + T-Qwen4' shortcut, or .\scripts\start.ps1), then run: .\scripts\connect.ps1 $($ids -join ' ')"; continue }
    switch ($id) {
        "opencode" { Connect-OpenCode $srv $plan }
        "hermes"   { Connect-Hermes $srv $plan }
        "openclaw" { Connect-OpenClaw $srv $plan }
    }
    if ($script:RunCmd.Contains($id)) { $script:Done += $id }
}
# for start.ps1's next steps: the context each app was set up for, and how to run it
if ($script:Done -and -not $DryRun) {
    $file = Join-Path $root "logs\connected.json"
    $rec = @{}
    $old = Read-Json $file
    if ($old -and $old -ne "invalid") { foreach ($p in $old.PSObject.Properties) { $rec[$p.Name] = $p.Value } }
    foreach ($id in $script:Done) { $rec[$id] = @{ ctx = $plan.Ctx; run = $script:RunCmd[$id]; setup = (Get-SetupVersion) } }
    New-Item -ItemType Directory -Force (Split-Path $file) | Out-Null
    $rec | ConvertTo-Json -Depth 4 | Out-File -Encoding utf8 $file
}

if ($srv.Running -and -not $NoCheck -and -not $DryRun) {
    Say ""
    Say "== Checking T-Qwen4 (one prompt, one tool call; can take a minute)"
    if (-not (Test-Server)) { AddNext "The server check failed: see $root\logs\server.log and relay.log." }
}
if ($plan -and -not $NoMcp -and -not $DryRun -and ($script:Done -contains "hermes" -or $script:Done -contains "openclaw")) {
    $names = @(Get-McpServers | ForEach-Object { $_.Name })
    if ($names) {
        AddNext ("Browser tools: open your browser with the nanobrowser extension (Brave or Edge) first. Check them with: " +
                 $(if ($script:Done -contains "openclaw") { "openclaw mcp probe $($names[0])" } else { "hermes mcp test $($names[0])" }))
    }
}

Say ""
Say "Next steps"
$n = 1
foreach ($line in $script:Next) { Say ("  {0}. {1}" -f $n, $line); $n++ }
if ($plan) { Say ("  {0}. The model must be running whenever you use an app: start it with the 'OpenCode + T-Qwen4' shortcut or .\scripts\start.ps1." -f $n) }

