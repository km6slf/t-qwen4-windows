# t-qwen4-windows

Notes and scripts for running [TernaryNet/T-Qwen4-35B-A3B-GGUF](https://huggingface.co/TernaryNet/T-Qwen4-35B-A3B-GGUF)
on Windows with an NVIDIA GPU: tested on a 12 GB RTX 50-series laptop, and sized automatically for smaller cards
(6-8 GB) by keeping part of the model in system RAM.

This is an unofficial community write-up. It is not affiliated with TernaryNet or Qwen.

**Community:** questions, results and help on [Discord](https://discord.gg/weAmrTWFkW).

> **Status: working on the test machine.** Build, benchmarks, context-fit tests and the continuation relay were all run there (see Results).

## Quick start

First install the [requirements](#requirements), clone this repo, and download the two model files into `models\`
(about 32 GB):

```powershell
git clone https://github.com/km6slf/t-qwen4-windows.git; cd t-qwen4-windows
pip install -U huggingface_hub
hf download TernaryNet/T-Qwen4-35B-A3B-GGUF --local-dir models
```

Then:

```powershell
.\scripts\build.ps1             # once (~15 min): builds TernaryNet's llama.cpp fork with CUDA for your GPU
.\scripts\start.ps1             # llama-server + continuation relay, sized to your GPU; Ctrl+C stops both
.\scripts\start.ps1 -Detach     # same, in the background; stop with .\scripts\stop.ps1
.\scripts\launch-opencode.ps1   # frees the GPU, starts the model in its own window, opens OpenCode on it
.\scripts\connect.ps1 all       # sets up OpenCode, Hermes Agent and OpenClaw for the running model (installs missing ones)
```

After the first `connect.ps1` run, new terminals have the `t-qwen4-windows` command (`bin\` is put on `PATH`):

```powershell
t-qwen4-windows launch hermes      # start the model if needed, set the app up on first use, open it in this folder
t-qwen4-windows launch openclaw    # (or opencode; the "OpenCode + T-Qwen4" desktop shortcut does the same)
t-qwen4-windows update             # newest scripts from GitHub, then reconnect the apps
t-qwen4-windows status             # is the model running, which apps are installed
t-qwen4-windows help               # also: connect, start, stop
```

`update` (`scripts\update.ps1`) runs `git pull` in this folder: the model files, the runner in `llama.cpp\build\bin` and
`logs\` are not in git and stay. It stops without changing anything if a file from GitHub was edited here, and
reconnects the apps afterwards (at once if the model runs, otherwise at their next launch).

**No build needed (RTX 20-50):** instead of `build.ps1`, download `t-qwen4-llama-server-win-x64-cuda13-rtx20-50.zip` from the [latest release](https://github.com/km6slf/t-qwen4-windows/releases/latest) and unzip it into this folder (it fills `llama.cpp\build\bin`). It is built for RTX 20, 30, 40 and 50 series GPUs and includes the CUDA runtime, so it needs only an NVIDIA driver 580 or newer: no CUDA Toolkit or Visual Studio. To make such a build yourself, run `.\scripts\build.ps1 -CudaArch "75;86;89;120"`: with a `-CudaArch` other than `native` it copies the CUDA runtime next to the program.

Point your client at `http://127.0.0.1:8070/v1` (OpenAI-compatible; llama-server itself is on 8071). The relay
drafts a handoff document at 73% of the context (72k of 96k) and, past 90% (88k), sends the conversation on as system prompt + handoff +
the last 4 user turns, with a note in the reply suggesting a new session. Options: `-Ctx`, `-K`/`-V` (KV cache
type), `-CpuMoe`, `-ReserveMiB`, `-HandoffAt`, `-CompactAt`, `-KeepTurns`, `-CacheRamMiB`. Close other GPU apps
first: whatever they use is taken from the model's context or speed.

### Smaller GPUs: automatic VRAM check

`start.ps1` reads the free GPU memory and picks the context size and how many layers' experts (`--n-cpu-moe`)
stay in system RAM. Experts in RAM cost far more speed than a shorter context, so it first shrinks the context
(96k down to 32k), then moves experts. Give `-Ctx` to keep a context size (experts move instead), or `-CpuMoe` to
choose the split yourself. Strata, LM Studio and llama.cpp's own `--fit` can't do this here: Strata and LM Studio
can't load this model's weight types, and `--fit` refuses to run when tensor overrides are set, which this model
needs for its per-layer table.

Measured at 32k context on the 12 GB test machine (a slower CPU or RAM will lower the speeds with experts in RAM):

| Experts in RAM (of 40 layers) | GPU memory | Prompt tok/s | Generate tok/s | Chosen automatically for |
|---|---|---|---|---|
| 0  | 9.6 GB | 2,309 | 129 | 12 GB (at 96k) |
| 4  | 9.1 GB (peak) | 2,295 | 75 | 10 GB (at 32k; 2-4 layers, depending on what the desktop uses) |
| 10 | 7.9 GB | 1,785 | 38 | |
| 14-17 | ~7.2 GB | | ~30 | 8 GB |
| 20 | 6.2 GB | 1,446 | 25 | |
| 26-29 | ~5 GB | | ~18 | 6 GB |
| 30 | 4.5 GB | 1,260 | 16 | |
| 40 | 2.8 GB | 1,150 | 12 | 4 GB |

If decode is much slower than this, Windows is spilling into shared GPU memory: start with `-ReserveMiB 800`.

`t-qwen4-windows launch <app>` (`scripts\launch.ps1`; `launch-opencode.ps1` is the desktop shortcut's copy of
`launch opencode`) unloads LM Studio models (and stops a Strata runtime if you pass `-StrataProfile <name>`), starts
`start.ps1` in a minimized window (closing it stops the model), runs `connect.ps1` for the app when it was never set
up, was set up for another context size, or after an update changed its settings, then opens the app in Windows
Terminal. For OpenCode it also restarts the background service with
`OPENCODE_CONFIG_CONTENT={"model":"tqwen4/t-qwen4-35b-a3b"}` (skipped if an OpenCode window is open).

### Connect an app: `scripts/connect.ps1`

`connect.ps1` sets up [OpenCode](https://opencode.ai), [Hermes Agent](https://github.com/NousResearch/hermes-agent)
and [OpenClaw](https://openclaw.ai) for the model that is running:

```powershell
.\scripts\connect.ps1                     # list: installed version, tested version, where each runs from
.\scripts\connect.ps1 opencode            # one app (or: hermes, openclaw, all)
.\scripts\connect.ps1 all -Install        # also install each app, or switch it to the tested version
.\scripts\connect.ps1 all -DryRun         # show what would change
```

For each app it:

1. **Finds an existing install** (version, how it was installed, a second copy on `PATH`) and leaves it as it is.
   A missing app is installed (after asking) from its official source, at the version tested with T-Qwen4:

   | App | Tested | Installed with |
   |---|---|---|
   | OpenCode | 2.5.1 | `npm install -g @opencode/cli@2.5.1` |
   | Hermes Agent | 2026.9.24 | Hermes's own `install.ps1`, at tag `v2026.9.24` |
   | OpenClaw | 2026.10.35 (extended-stable) | `npm install -g openclaw@2026.10.35` (Node 24.16+ or 26.1+) |

   `-Install` switches an installed app to the tested version, `-Latest` takes the newest release instead. Each
   command ends up on `PATH`, so `opencode`, `hermes` and `openclaw doctor` work in any new terminal. The
   settings turn off each app's own update check, so it stays on the version that was tested.
2. **Writes the app's settings for the running server**, merged into the app's own config: the context is read from
   the server, and the app compacts its conversation at 60% of it, before the relay drafts its handoff at 73%. The
   relay then only steps in when one turn jumps past both. Other providers, models and MCP servers stay; a backup
   (`*.tqwen4-bak-<time>`) is made first, and a run that would change nothing writes nothing. Hermes and OpenClaw
   are changed through their own `hermes config set` and `openclaw config patch` (which keep comments and check
   the schema).
3. **Copies OpenCode's local MCP servers** (the nanobrowser browser bridge, KeePass) into Hermes and OpenClaw, so
   they get the same browser tools. The side panel's conversation view and replies, and OpenCode skills and
   plug-ins, work with OpenCode only.
4. **Checks the server** with one prompt and one tool call, and **prints the next steps**.

An app whose default model is something else is asked first (`-MakeDefault` / `-KeepDefault` answer up front).
Kept, OpenCode and OpenClaw list T-Qwen4 next to it, and Hermes gets a separate profile: `hermes -p tqwen4`.
`start.ps1` ends with the next steps too, and names the apps to connect again when it picked a different context
than they were set up for.

### OpenCode provider

What `connect.ps1 opencode` writes (here for a 96k context with OpenCode's `compaction.buffer` at 13,672):

```json
"tqwen4": {
  "package": "@opencode/ai/providers/openai-compatible",
  "name": "T-Qwen4 ternary (local)",
  "settings": { "baseURL": "http://127.0.0.1:8070/v1", "apiKey": "tqwen4-local" },
  "models": { "t-qwen4-35b-a3b": {
    "name": "T-Qwen4-35B-A3B ternary (llama.cpp + relay)", "type": "chat",
    "capabilities": { "tools": true, "input": ["text"], "output": ["text"], "reasoning": { "supported": true } },
    "compatibility": { "reasoningField": "reasoning_content" },
    "limit": { "context": 98304, "input": 72654, "output": 12288 }
  } }
}
```

The limits are deliberate. OpenCode compacts at `min(input, context) - compaction.buffer`, a single setting for
every model, so the input limit carries the per-model point: 72,654 - 13,672 = 58,982, 60% of the context. Its
summary request then still fits under the relay's handoff point. The output cap is an eighth of the context (at
least 4,096, at most 16,384), so a compaction summary or a whole file written in one tool call is not cut off. The fork
accepts per-request reasoning controls (`reasoning_budget_tokens`, `reasoning_effort: "none"`).

### Security

The relay sends CORS headers only to browser extensions (`chrome-extension://`, `moz-extension://`) and pages on
this machine, so other websites cannot use the model from your browser. llama-server runs with
`--cors-origins localhost` (by default it allows any origin), and the relay drops `Origin`/`Referer` when
forwarding.

## Why

T-Qwen4-35B-A3B is a ~2.1 bits-per-weight build of Qwen4-35B-A3B. The core weights are about
10 GB, small enough to keep on a 12 GB GPU. The model card covers Linux/macOS with CUDA or Metal,
but not Windows, and the GGUF needs TernaryNet's llama.cpp fork (stock llama.cpp cannot load it).
TernaryNet publishes no prebuilt binaries.

## Test machine

| Part | Spec |
|---|---|
| GPU | RTX 50-series laptop GPU, 12 GB |
| RAM | 64 GB |
| OS | Windows 11 |

## Requirements

- An NVIDIA GPU, RTX 20-series or newer (CUDA 13 dropped older cards), with a current driver
- NVIDIA CUDA Toolkit 12.8 or newer (13.x tested)
- Visual Studio 2022 or newer with the "Desktop development with C++" workload (provides MSVC, CMake, Ninja)
- Git, and Python 3.10+ (for the relay; standard library only)
- ~32 GB disk for the two GGUF files; 32 GB RAM or more (the 21.8 GB per-layer table, plus any experts kept in RAM)

## Plan

1. Build `TernaryNet/llama.cpp` (branch `qwen4`, tag `t-qwen4-v1-086ac61`) with CUDA on Windows.
2. Download both GGUF parts and verify their SHA-256 against the model card.
3. Run `llama-server` at 16k context with the default f16 KV cache; record VRAM and speed.
4. Try quantized KV cache (`-ctk`/`-ctv` q8_0, q8_0/q4_0, q4_0) and find the largest context that fits in 12 GB.
5. Publish scripts and results here.

## Estimated KV cache size

Only 10 of the model's 40 layers use full attention (2 KV heads x 256 dims); the other 30 are
Gated DeltaNet with a fixed ~60 MiB state. Estimates, to be checked:

| Context | f16 | q8_0 | K q8_0 / V q4_0 | q4_0 |
|---|---|---|---|---|
| 16k | 0.31 GiB | 0.17 | 0.13 | 0.09 |
| 64k | 1.25 GiB | 0.66 | 0.51 | 0.35 |
| 128k | 2.5 GiB | 1.33 | 1.02 | 0.70 |

## Results (12 GB RTX 50-series laptop GPU, 64 GB RAM, CUDA 13)

Build: `scripts/build.ps1` (VS 2022 toolchain, CUDA architecture of the local GPU). CUDA 13 keeps its DLLs in
`bin\x64`; the scripts add that folder to PATH.

### Largest context that stays in VRAM (`scripts/fit-test.ps1`)

Windows does not fail when VRAM runs out: the driver silently spills into shared system memory and
decode speed collapses (to 5-8 tok/s here). A spill shows up as GPU memory that stops growing at about 11.75 GB.

| KV cache (K/V) | Largest clean context | GPU memory there |
|---|---|---|
| f16 / f16 | ~96k (112k spills) | 11.73 GB |
| q8_0 / q8_0 | 128k (160k spills a little) | 11.37 GB |
| q8_0 / q4_0 | 160k | 11.52 GB |
| q4_0 / q4_0 | 224k (256k spills) | 11.62 GB |

### Decode speed as the context fills (`llama-bench`, tok/s)

| KV cache | empty | 32k | 64k | 90-96k | 120k |
|---|---|---|---|---|---|
| f16 / f16 | 142 | 120 | 103 | 103 (90k) | does not fit |
| q8_0 / q8_0 | 134 | 88 | 64 | 52 (96k) | 45 |
| q8_0 / q4_0 | 134 | 75 | 52 | | 33 |
| q4_0 / q4_0 | 129 | 85 | 64 | | 44 |

A quantized KV cache saves memory but costs decode speed at depth with this model. The sparse
attention still runs flash attention over the whole cache, and the quantized flash-attention path is
slower. Prompt processing is 1,300-2,800 tok/s in every configuration.

### Recall (`scripts/needle-test.py`)

Six codes hidden at evenly spread depths: all four configurations found 6/6 (f16 at 92k tokens; q8_0,
q4_0 and q8_0/q4_0 at 124k). This test is easy; it does not tell the cache types apart.

## Long conversations: `scripts/context-relay.py`

An OpenAI-compatible relay in front of llama-server (client -> :8070 -> llama-server :8071). It reads
llama-server's token counts after every reply. When a conversation first reaches `--handoff-at` tokens it
asks the model, in the background, for a handoff document (`handoffs/*.md`, also `handoffs/LATEST.md`).
With `--compact-at`, a conversation past that size is sent on as system prompt + handoff + the last few
user turns, so it can keep going. Cuts are made only at user messages, so tool calls are never separated
from their results. Before sending, it also estimates the request's size (last measured size + new
messages), so one large message cannot overflow the context before compaction starts. If llama-server
still rejects a non-streamed request as too long, the relay retries it once, compacted.

Compacted replies that end a turn get a visible note: what the model now sees, how old the handoff is,
and a suggestion to start a new session from `handoffs/LATEST.md`. Replies that are tool calls are left
untouched. Opening the new session is up to the client (the relay cannot do it), so for now that step is
manual: start a new chat whose first message points to the handoff file.

**Browser agent** (an OpenCode agent driving a browser through an MCP server, 9 test tasks on local fixture
pages, text-only): 9/9 passed, 10-91 s each. Tool calls work without any tool-name repair.

**Real-model test** (`scripts/relay-longchat-test.py`, 96k f16, handoff 72k, compact 88k): nine
~10k-token source files, one per turn, at 103-120 tok/s. At 75.8k tokens the relay drafted the handoff (8 s).
The next request was estimated at 96.8k, so it was compacted to 42k before sending. Asked afterwards about
file 1, which was by then only in the handoff, the model described it correctly and listed all nine files.

## License

Scripts and notes in this repository: MIT (see `LICENSE`). The model is Apache-2.0 (see the
model card); llama.cpp and the TernaryNet fork carry their own licenses.
