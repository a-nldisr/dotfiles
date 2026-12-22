# vLLM worker pool

One vLLM server that serves Qwen3.6-35B-A3B (int4) to several Hermes agents at
once, on the Beelink GTR9 Pro (Ryzen AI Max+ 395, Radeon 8060S, gfx1151, 128 GB
unified memory). It runs as a systemd user unit, bound to 127.0.0.1.

Status: files written, not yet built, started or benchmarked. Steps 1 to 7 below
take it from here.

## Layout

| File | What lives there |
|---|---|
| `flake.nix`, `flake.lock`, `uv.lock` | vLLM, torch, triton and the ROCm runtime from the official ROCm wheels (wheels.vllm.ai, ROCm 10 / TheRock). Nothing else is installed with pip. |
| `config/qwen3.6-35b-a3b.yaml` | Every `vllm serve` setting: model, served name, host, port, context, memory share, parsers, sleep mode. |
| `vllm.env` | Machine-specific values only: `VLLM_BIN`, `VLLM_CONFIG`, `HF_HOME`, `VLLM_SERVER_DEV_MODE`, the GPU sysfs card, the Ollama benchmark target. |
| `systemd/vllm.service` | The user unit. Contains no paths or machine values. |
| `scripts/vllm-ctl.sh` | All logic: install, link, serve, wait, start, stop, test, sleep, wake, bench. The unit runs it too. |
| `Taskfile.yaml` | `task <name>` wrappers around the script. |

Why the unit starts vLLM through the script: systemd's `EnvironmentFile=` does
not expand `${HOME}`, so `vllm.env` could not stay free of usernames and repo
paths. The unit calls `~/.config/vllm/vllm-ctl`, a symlink to
`scripts/vllm-ctl.sh`; the script follows the symlink back to this directory,
sources `vllm.env` and runs `vllm serve --config $VLLM_CONFIG`.

What gets created outside the repo (all by `task setup`):

```
~/.local/state/vllm                   out-link (GC root) of the flake's vllm
~/.config/vllm/vllm-ctl            -> scripts/vllm-ctl.sh
~/.config/systemd/user/vllm.service -> systemd/vllm.service
~/.local/state/vllm-bench/*.json      benchmark results
```

`task link` keeps any real file it would replace as `<name>.bckup`.

## Versions (from uv.lock)

| Package | Version |
|---|---|
| vllm | 0.33.0rc1.dev573+g40941f2c4.rocm100 (nightly; 0.19 or newer is required for the Qwen3.6 parsers) |
| torch | 2.13.0+rocm10.0.0 |
| triton | 3.8.0+git669b31ac |
| ROCm | 10.0.0 (TheRock pip SDK) |
| compressed-tensors | 0.17.0 |
| transformers | 5.22.1 |

GPU kernel packages: gfx1151 and gfx115x only. The amdsmi APU patch is applied,
so vLLM sees the unified GTT pool (about 124 GiB) instead of the 0.5 GiB VRAM
carve-out.

MoE backend: Triton. This nightly has an `rdna3` MoE backend, but it is gated
to gfx1100. AMD's faster `rdna_hybrid` MoE backend (vllm-project/vllm PR
#65754) is not in it; check the PR before switching to a newer nightly, and do
not build from the PR while it is unmerged.

## Prerequisites (once, as your own account)

Run everything as the account that should own the unit. Never root, never sudo
(except for linger).

1. Make the control script executable (the unit runs it directly):
   ```
   chmod +x scripts/vllm-ctl.sh
   ```
2. GPU access: your user must be in `render` and `video` (`/dev/kfd` and
   `/dev/dri/renderD*` need read/write). Check with `id`. The flake's wrapper
   refuses to start without it.
3. Linger, so the user unit runs without a login session (the Hermes gateway
   needs this too, so it is probably already set):
   ```
   loginctl show-user "$(id -un)" -p Linger
   sudo loginctl enable-linger "$(id -un)"   # only if it says no
   ```
4. `nix`, `task`, `curl` and `jq` on PATH.
5. Confirm `HF_HOME` in `vllm.env` is where you want the weights (about 20 GB).

## Memory: read this before starting

vLLM reserves its whole share at startup (`gpu-memory-utilization` in the YAML,
a fraction of about 124 GiB) and fails if that much is not free. The config uses
0.30, about 37 GiB: about 20 GiB of weights plus KV cache for 8 x 64K tokens.

When the architect model (qwen3.8-flash-next, about 93 GB) is loaded in Ollama,
about 82 GiB of GTT is in use and only about 8 GiB is available. Neither this
model nor a much smaller one fits next to it. Free the memory first (unload the
architect model in Ollama, or start vLLM while it is idle).

Check what is free:

```
task mem          # VRAM and GTT use from sysfs
ollama ps         # what Ollama has loaded
free -g
```

If you size `gpu-memory-utilization` down to fit, keep at least a few GiB for
the OS, and watch the "Maximum concurrency" line in step 4: below 8 for
65536-token requests means not all agents get full context at once.

## Steps

### 1. Build and link

```
cd environments/vllm
task setup        # = task install (nix build, GC root) + task link (symlinks, daemon-reload)
```

`task install` ends with `vllm --version`; it must print 0.19 or newer.
`task link` does not enable the unit. Do not enable it at boot; agent-dispatch
may control it later.

### 2. Start and follow the journal

In one terminal:

```
task logs
```

In another:

```
task start        # returns when /health answers, prints the load time
task status       # unit state, served model, is_sleeping, max concurrency line
```

Record:
- the load time (`task start` and the journal line "vllm ready ... after Ns"),
- the log line "Maximum concurrency for 65,536 tokens per request: N.NNx",
- any errors or warnings.

The first start downloads the weights, so it takes much longer than later ones.

### 3. Tool calls and reasoning

```
task test
```

Sends a chat completion with a `get_weather` tool. Passes only when the response
has structured `tool_calls`, a separate `reasoning` field, and no raw `<think>`
or `<tool_call>` markup in `content`.

Plain checks by hand:

```
curl -s http://127.0.0.1:8000/v1/models | jq
```

### 4. Sleep mode

```
task sleep        # POST /sleep?level=2, prints memory freed (sysfs before/after)
task status       # is_sleeping: true
task wake         # POST /wake_up + reload_weights + reset_prefix_cache, timed
task test         # must still pass after waking
```

Level 2 discards the weights, so `wake` reloads them from disk; that is most of
the wake time. Level 1 (`task sleep -- 1`) keeps the weights in CPU memory,
which on this unified-memory machine frees little. If sleep or wake fails on
this GPU, note the error; do not work around it.

### 5. Benchmark

AMD's parameters: random dataset, 1920 input tokens, 128 output tokens,
`--ignore-eos`.

```
task bench                # concurrency 1, 4 and 8
task bench -- 16 32       # other concurrency levels
task bench-ollama         # one request at a time against Ollama's qwen3.6:35b-a3b
task table                # summary of everything in ~/.local/state/vllm-bench
```

`task bench-ollama` makes Ollama load qwen3.6:35b-a3b, so free the memory for
it first (stop vLLM or put it to sleep). Ollama ignores `ignore_eos`; check
the "output tokens" column to see whether it really produced 128 tokens per
request.

Reference numbers to compare against:

| Source | Concurrency | Total output tok/s |
|---|---|---|
| AMD, vLLM Triton backend, gfx1151 | 1 | 32.2 |
| AMD, vLLM Triton backend, gfx1151 | 8 | 55.4 |
| AMD, vLLM Triton backend, gfx1151 | 32 | 78.4 |
| Ollama, qwen3.6:35b-a3b, Strix Halo | 1 | about 54.5 |

vLLM is slower than Ollama for one request and only pays off with several
agents running at once. Switch the worker profiles only if the measured total
throughput at your real concurrency clearly beats Ollama.

Once everything works, try removing `enforce-eager` from the YAML, restart, and
rerun `task bench` to see whether graph capture helps.

### 6. Stop

```
task stop
```

## Hermes worker profile settings (not applied)

If the benchmark favors vLLM, each worker profile (default, coder, qa,
investigator) in `~/.hermes/profiles/<name>/config.yaml` would point at the
server with these model settings. Profiles are rendered by
`environments/hermes/scripts/hermes-config-setup.sh`, so change them there,
not by hand.

| Setting | Value | Source |
|---|---|---|
| `base_url` | `http://127.0.0.1:8000/v1` | `host` and `port` in the YAML |
| `default` | `qwen3.6-35b-a3b` | `served-model-name` in the YAML |
| `context_length` | `65536` | `max-model-len` in the YAML |

No API key is needed (none is configured). The architect profile stays on
Ollama.

## Changing the model

Only the YAML changes: `model`, `served-model-name` and
`gpu-memory-utilization` (plus the parsers if the model family differs). Rename
the file to match and update `VLLM_CONFIG` in `vllm.env`. Requirements for
gfx1151: int4 compressed-tensors or GPTQ (symmetric); avoid FP8 (no native FP8
on RDNA 3.5), MXFP4 and NVFP4. Hermes needs at least 64K context and reliable
tool calls, which rules out most models much smaller than this one.

## Troubleshooting

| Symptom | Likely cause |
|---|---|
| `no read/write access to /dev/kfd` | Not in `render`/`video`, or not logged in again after joining. |
| `vllm-ctl: ... missing; run: task install` | Out-link not built, or garbage-collected before `task install` created the GC root. |
| Startup fails with a free-memory error | `gpu-memory-utilization` is more than is free. Free memory or lower it. |
| `uv.lock was not generated from the current settings` | `settings` in flake.nix changed; run `nix run .#lock`. |
| `task start` times out after 30 minutes | Weight download still running or stuck; check `task logs`. |
| `/sleep` returns 404 | `VLLM_SERVER_DEV_MODE=1` not set (check `vllm.env`) or `enable-sleep-mode` missing. |
| Reasoning text inside `content` | `reasoning-parser` missing or wrong in the YAML. |
| Tool calls returned as text | `enable-auto-tool-choice` or `tool-call-parser: qwen3_coder` missing. |

## Security

The server binds to 127.0.0.1 only. `/sleep`, `/wake_up`, `/is_sleeping`,
`/collective_rpc` and `/reset_prefix_cache` are enabled by
`VLLM_SERVER_DEV_MODE` and have no authentication; never bind to 0.0.0.0 with
this env file.
