#!/usr/bin/env bash
# vllm-ctl.sh: install, link, run and test the vLLM worker pool.
#
# Usage: scripts/vllm-ctl.sh <command> [args]
#   install          build the flake's vllm and GC-root it at VLLM_OUT_LINK
#   link             symlink the unit into ~/.config/systemd/user and this
#                    script to ~/.config/vllm/vllm-ctl (never enables the unit)
#   serve            exec `vllm serve --config VLLM_CONFIG` (the unit's ExecStart)
#   wait [SECONDS]   block until /health answers (the unit's ExecStartPost)
#   start | stop     start or stop the user unit; start reports the load time
#   logs             follow the unit's journal
#   status           unit state, served models, sleep state, KV concurrency line
#   mem              amdgpu VRAM and GTT use from sysfs
#   test             chat completion with a tool: needs structured tool_calls
#                    and reasoning kept out of content
#   sleep [LEVEL]    POST /sleep (default level 2), report the memory freed
#   wake             POST /wake_up (plus weight reload after level 2), timed
#   bench [C ...]    vllm bench serve at each concurrency (default 1 4 8)
#   bench-ollama     the same benchmark against Ollama, one request at a time
#   table            markdown table of all saved benchmark results
#
# Values come from vllm.env (machine) and the YAML config it names (serve
# settings). This script resolves its own symlink to find both, so the unit
# and Taskfile need no paths.

set -euo pipefail

VLLM_DIR="$(cd "$(dirname "$(readlink -f "${BASH_SOURCE[0]}")")/.." && pwd)"
export VLLM_DIR

set -a
# shellcheck source=../vllm.env disable=SC1091
source "$VLLM_DIR/vllm.env"
set +a

UNIT_FILE="$VLLM_DIR/systemd/vllm.service"
UNIT="$(basename "$UNIT_FILE")"
UNIT_DIR="$HOME/.config/systemd/user"
CTL_LINK="$HOME/.config/vllm/vllm-ctl"

# AMD's gfx1151 benchmark shape: random prompts, 1920 tokens in, 128 out.
BENCH_INPUT_LEN=1920
BENCH_OUTPUT_LEN=128
# Requests per run: this many per concurrent slot, at least BENCH_MIN_PROMPTS.
BENCH_PROMPTS_PER_SLOT=4
BENCH_MIN_PROMPTS=8
BENCH_RESULT_DIR="${XDG_STATE_HOME:-$HOME/.local/state}/vllm-bench"

die() { echo "vllm-ctl: $*" >&2; exit 1; }

need() {
  local c
  for c in "$@"; do command -v "$c" >/dev/null || die "$c not found on PATH"; done
}

# Value of a top-level `key: value` line in the YAML config.
cfg() {
  local value
  value="$(awk -v k="$1" '
    { line = $0; sub(/[[:space:]]+#.*/, "", line) }
    line ~ "^" k ":" { sub("^" k ":[[:space:]]*", "", line); print line; exit }
  ' "$VLLM_CONFIG")"
  value="${value%\"}"
  value="${value#\"}"
  [ -n "$value" ] || die "no '$1' in $VLLM_CONFIG"
  printf '%s\n' "$value"
}

base_url() { echo "http://$(cfg host):$(cfg port)"; }

post() { curl -fsS -X POST "$(base_url)$1" "${@:2}"; }

mem_bytes() { cat "/sys/class/drm/$VLLM_DRM_CARD/device/mem_info_$1"; }
used_total() { echo $(( $(mem_bytes vram_used) + $(mem_bytes gtt_used) )); }
gib() { awk -v b="$1" 'BEGIN { printf "%.2f GiB", b / 1073741824 }'; }

now() { date +%s.%N; }
elapsed() { awk -v a="$1" -v b="$(now)" 'BEGIN { printf "%.1f", b - a }'; }

cmd_install() {
  need nix
  mkdir -p "$(dirname "$VLLM_OUT_LINK")"
  nix build "$VLLM_DIR#vllm" --out-link "$VLLM_OUT_LINK"
  # shellcheck disable=SC2153 # set by vllm.env
  echo "$VLLM_BIN -> $(readlink -f "$VLLM_BIN")"
  "$VLLM_BIN" --version
}

# Symlink $2 at $1. A real file already there is kept as $1.bckup.
link_one() {
  local target="$1" source="$2"
  mkdir -p "$(dirname "$target")"
  if [ -e "$target" ] && [ ! -L "$target" ]; then
    cp -a "$target" "$target.bckup"
    echo "kept existing $target as $target.bckup"
  fi
  ln -sfn "$source" "$target"
  echo "$target -> $source"
}

cmd_link() {
  link_one "$CTL_LINK" "$VLLM_DIR/scripts/vllm-ctl.sh"
  link_one "$UNIT_DIR/$UNIT" "$UNIT_FILE"
  systemctl --user daemon-reload
  echo "linked, not enabled; start with: task start"
}

cmd_serve() {
  [ -x "$VLLM_BIN" ] || die "$VLLM_BIN missing; run: task install"
  [ -f "$VLLM_CONFIG" ] || die "$VLLM_CONFIG missing"
  exec "$VLLM_BIN" serve --config "$VLLM_CONFIG"
}

cmd_wait() {
  need curl
  local timeout="${1:-1800}" start url
  start="$(now)"
  url="$(base_url)/health"
  until curl -fs -o /dev/null --max-time 5 "$url"; do
    if awk -v e="$(elapsed "$start")" -v t="$timeout" 'BEGIN { exit !(e >= t) }'; then
      die "no answer from $url after ${timeout}s"
    fi
    sleep 2
  done
  echo "vllm ready at $(base_url) after $(elapsed "$start")s"
}

cmd_start() {
  local start
  start="$(now)"
  systemctl --user start "$UNIT"
  echo "$UNIT ready after $(elapsed "$start")s"
}

cmd_stop() { systemctl --user stop "$UNIT"; }

cmd_logs() { journalctl --user -u "$UNIT" -f -o cat; }

cmd_status() {
  need curl jq
  systemctl --user show "$UNIT" -p ActiveState,SubState,NRestarts --value | paste -sd' '
  journalctl --user -u "$UNIT" -o cat --no-pager | grep -i 'maximum concurrency' | tail -n1 || true
  curl -fsS "$(base_url)/v1/models" | jq -r '.data[] | "\(.id)  max_model_len=\(.max_model_len)"'
  printf 'is_sleeping: '
  curl -fsS "$(base_url)/is_sleeping" | jq -r '.is_sleeping'
}

cmd_mem() {
  local kind
  for kind in vram gtt; do
    printf '%-4s used %s of %s\n' "$kind" \
      "$(gib "$(mem_bytes "${kind}_used")")" "$(gib "$(mem_bytes "${kind}_total")")"
  done
}

cmd_test() {
  need curl jq
  local request response
  request="$(jq -n --arg model "$(cfg served-model-name)" '{
    model: $model,
    max_tokens: 2048,
    messages: [{role: "user", content: "What is the weather in Amsterdam right now? Use the tool."}],
    tools: [{type: "function", function: {
      name: "get_weather",
      description: "Current weather for a city",
      parameters: {type: "object", properties: {city: {type: "string"}}, required: ["city"]}
    }}],
    tool_choice: "auto"
  }')"
  response="$(post /v1/chat/completions -H 'Content-Type: application/json' -d "$request")"
  echo "$response" | jq '.choices[0] | {
    finish_reason,
    tool_calls: .message.tool_calls,
    content: .message.content,
    reasoning: ((.message.reasoning // .message.reasoning_content // "") | .[0:300])
  }'
  echo "$response" | jq -e '.choices[0].message.tool_calls | length > 0' >/dev/null \
    || die "FAIL: no structured tool_calls"
  echo "$response" | jq -e '.choices[0].message | (.reasoning // .reasoning_content // "") | length > 0' >/dev/null \
    || die "FAIL: no separate reasoning field"
  echo "$response" | jq -e '(.choices[0].message.content // "") | test("<think>|<tool_call>") | not' >/dev/null \
    || die "FAIL: raw think or tool_call markup leaked into content"
  echo "PASS: structured tool_calls, reasoning kept separate"
}

cmd_sleep() {
  need curl
  local level="${1:-2}" before start
  before="$(used_total)"
  start="$(now)"
  post "/sleep?level=$level" >/dev/null
  echo "slept (level $level) in $(elapsed "$start")s, freed $(gib $(( before - $(used_total) )))"
  cmd_mem
}

# Level 2 sleep discards the weights; wake_up only reallocates them, so the
# weights are reloaded from disk and the stale prefix cache dropped.
cmd_wake() {
  need curl jq
  local before start
  before="$(used_total)"
  start="$(now)"
  post /wake_up >/dev/null
  post /collective_rpc -H 'Content-Type: application/json' -d '{"method": "reload_weights"}' >/dev/null
  post /reset_prefix_cache >/dev/null
  echo "woke (with weight reload) in $(elapsed "$start")s, took back $(gib $(( $(used_total) - before )))"
  cmd_mem
}

run_bench() {
  local name="$1" concurrency="$2" prompts
  shift 2
  prompts=$(( concurrency * BENCH_PROMPTS_PER_SLOT ))
  [ "$prompts" -ge "$BENCH_MIN_PROMPTS" ] || prompts=$BENCH_MIN_PROMPTS
  mkdir -p "$BENCH_RESULT_DIR"
  echo "== $name, concurrency $concurrency, $prompts prompts"
  "$VLLM_BIN" bench serve "$@" \
    --tokenizer "$(cfg model)" \
    --dataset-name random \
    --random-input-len "$BENCH_INPUT_LEN" \
    --random-output-len "$BENCH_OUTPUT_LEN" \
    --ignore-eos \
    --num-prompts "$prompts" \
    --max-concurrency "$concurrency" \
    --percentile-metrics ttft,tpot,itl \
    --metric-percentiles 50 \
    --save-result \
    --result-dir "$BENCH_RESULT_DIR" \
    --result-filename "$name-c$concurrency.json"
}

cmd_bench() {
  [ $# -gt 0 ] || set -- 1 4 8
  local c
  for c in "$@"; do
    run_bench vllm "$c" \
      --backend vllm \
      --base-url "$(base_url)" \
      --model "$(cfg model)" \
      --served-model-name "$(cfg served-model-name)"
  done
  cmd_table
}

# Ollama ignores ignore_eos; check total_output_tokens in the result file to
# see whether every request really produced BENCH_OUTPUT_LEN tokens.
cmd_bench_ollama() {
  run_bench ollama 1 \
    --backend openai-chat \
    --base-url "$OLLAMA_BASE_URL" \
    --endpoint /v1/chat/completions \
    --model "$OLLAMA_BENCH_MODEL"
  cmd_table
}

cmd_table() {
  need jq
  local f
  echo "| run | concurrency | total output tok/s | tok/s per agent | median TTFT (ms) | output tokens |"
  echo "|---|---|---|---|---|---|"
  for f in "$BENCH_RESULT_DIR"/*.json; do
    [ -e "$f" ] || continue
    jq -r --arg run "$(basename "$f" .json)" '
      "| \($run) | \(.max_concurrency) | \((.output_throughput * 10 | round) / 10)"
      + " | \((.output_throughput / .max_concurrency * 10 | round) / 10)"
      + " | \(.median_ttft_ms | round) | \(.total_output_tokens) |"
    ' "$f"
  done
}

cmd="${1:-}"
[ $# -gt 0 ] && shift
case "$cmd" in
  install | link | serve | wait | start | stop | logs | status | mem | test | sleep | wake | bench | bench-ollama | table)
    "cmd_${cmd//-/_}" "$@" ;;
  *)
    sed -n '2,/^$/p' "${BASH_SOURCE[0]}" | sed 's/^# \{0,1\}//' >&2
    exit 2 ;;
esac
