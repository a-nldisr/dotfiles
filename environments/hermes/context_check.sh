#!/usr/bin/env bash
# hermes-context.sh
#
# check (default, read-only): report the context window and output limits a
#   Hermes profile runs with, the window Ollama really gives the model, when
#   Hermes compresses, whether a bigger window fits in GPU memory, system
#   memory pressure, the other profiles' models, and truncation in the logs.
#
# fix: give the profile's Ollama model a bigger window. Creates an Ollama
#   variant with num_ctx baked into a Modelfile (Hermes's num_ctx does not
#   reach Ollama over the OpenAI-compatible /v1 endpoint), points Hermes at it
#   with a matching context_length and a max_tokens budget, swaps the loaded
#   model, restarts the gateway and re-runs check. Shows the plan and changes
#   nothing unless -y is given.

set -euo pipefail

usage() {
  cat <<EOF
Usage: ${0##*/} [check|fix] [options]

  check        Report only (default). Changes nothing.
  fix          Give the profile's Ollama model a bigger window (see the header
               of this script). Prints the plan; add -y to apply it.

  -p PROFILE   Hermes profile (default: \$HERMES_PROFILE or "architect").
               Use "default" for the root profile in \$HERMES_ROOT itself.
  -c TOKENS    Context window. check: the size to test for GPU fit (default:
               the profile's context_length). fix: the window to create
               (default: $fix_context).
  -m TOKENS    fix: model.max_tokens to set (default: $fix_max_tokens).
  -b MODEL     fix: base Ollama model (default: the profile's model.default
               without a trailing -<N>k variant suffix).
  -y           fix: apply the plan.
  -s SINCE     journalctl --since for the gateway log (default: "today").
  -n LINES     Max matching log lines per log source (default: 40).
  -h           Show this help.

Environment:
  HERMES_ROOT            Hermes root directory (default: ~/.hermes)
  HERMES_PROFILE         Default profile when -p is not given
  HERMES_BIN             hermes executable for fix (default: hermes on PATH)
  HERMES_MODELFILE_DIR   Where fix writes Modelfiles (default: ./ollama next
                         to this script, so they can live in your dotfiles)
EOF
}

# ---- Settings ----------------------------------------------------------------
mode="check"
profile="${HERMES_PROFILE:-architect}"
since="today"
max_lines=40
hermes_root="${HERMES_ROOT:-$HOME/.hermes}"
script_path="$(readlink -f "${BASH_SOURCE[0]}")"
script_dir="$(dirname "$script_path")"

# fix defaults. 131072 keeps Hermes's compression point (threshold x window,
# never below compression_floor) well below the window, with room for answers.
fix_context=131072
fix_max_tokens=16384
modelfile_dir="${HERMES_MODELFILE_DIR:-$script_dir/ollama}"

# Hermes needs roughly this much context, and its compressor never triggers
# below this many prompt tokens (MINIMUM_CONTEXT_LENGTH, hermes-agent #60103).
min_context=64000
compression_floor=64000
# Smallest healthy room left for an answer once the prompt reaches the
# compression point, when max_tokens is not set.
min_output_room=8192
# Hermes's compression threshold when config.yaml does not set one.
default_compression_threshold=0.5
# Below this much available system memory, report memory pressure.
min_available_gib=8
# Ollama defaults used when the service sets nothing.
default_num_parallel=1
default_kv_cache_type=f16
ollama_env_vars=(OLLAMA_CONTEXT_LENGTH OLLAMA_NUM_PARALLEL OLLAMA_MAX_LOADED_MODELS
                 OLLAMA_KEEP_ALIVE OLLAMA_KV_CACHE_TYPE OLLAMA_FLASH_ATTENTION OLLAMA_HOST)
ollama_unit="ollama.service"
# Seconds allowed for Ollama to load a large model.
model_load_timeout=900
# Log lines worth seeing: context detection, output truncation, compression.
log_pattern="context.length|context_length|num_ctx|finish_reason='length'|truncat|compress"
truncation_pattern="finish_reason='length'|response truncated|remained truncated"
# Config keys whose values are masked in the output. Matched at the end of the
# key name, so access_token is masked but max_tokens is not.
secret_keys="api_key|apikey|token|secret|password"
# Top-level config.yaml blocks to show.
config_blocks=(model custom_providers compression)

if [[ $# -gt 0 && "$1" != -* ]]; then
  mode="$1"
  shift
fi
case "$mode" in
  check|fix) ;;
  *) usage >&2; exit 2 ;;
esac

apply=false
context_arg=""
max_tokens_arg=""
base_model_arg=""
while getopts ":p:c:m:b:ys:n:h" opt; do
  case "$opt" in
    p) profile="$OPTARG" ;;
    c) context_arg="$OPTARG" ;;
    m) max_tokens_arg="$OPTARG" ;;
    b) base_model_arg="$OPTARG" ;;
    y) apply=true ;;
    s) since="$OPTARG" ;;
    n) max_lines="$OPTARG" ;;
    h) usage; exit 0 ;;
    *) usage >&2; exit 2 ;;
  esac
done

# Hermes home and gateway unit for a profile name.
profile_home() { if [[ "$1" == "default" ]]; then echo "$hermes_root"; else echo "$hermes_root/profiles/$1"; fi; }
profile_unit() { if [[ "$1" == "default" ]]; then echo "hermes-gateway.service"; else echo "hermes-gateway-$1.service"; fi; }

hermes_home="$(profile_home "$profile")"
unit="$(profile_unit "$profile")"
config="$hermes_home/config.yaml"

# ---- Helpers -----------------------------------------------------------------
warnings=0
section() { printf '\n=== %s ===\n' "$1"; }
warn()    { printf 'WARN: %s\n' "$*"; warnings=$((warnings + 1)); }
info()    { printf 'OK:   %s\n' "$*"; }
note()    { printf '      %s\n' "$*"; }
die()     { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
have()    { command -v "$1" >/dev/null 2>&1; }
is_int()  { [[ "$1" =~ ^[0-9]+$ ]]; }

# Print one top-level YAML block of FILE, with secret values masked.
yaml_block() {
  awk -v key="$2" '
    { sub(/\r$/, "") }
    $0 ~ "^" key ":" { inblock = 1; print; next }
    inblock && /^[^[:space:]#]/ { exit }
    inblock { print }
  ' "$1" \
    | sed -E "s/^([[:space:]]*[A-Za-z_]*(${secret_keys}):[[:space:]]*).+$/\1***/I"
}

# Value of KEY inside top-level BLOCK of FILE: quotes and trailing comments removed.
yaml_value() {
  yaml_block "$1" "$2" | awk -v k="$3" '
    $1 == k ":" {
      $1 = ""
      sub(/^[[:space:]]+/, "")
      sub(/[[:space:]]+#.*$/, "")
      gsub(/["\047]/, "")
      print
      exit
    }'
}

# Ollama /api/ps JSON on stdin -> "name<TAB>context<TAB>size<TAB>size_vram" per loaded model.
json_models() {
  if have jq; then
    jq -r '.models[]? | "\(.name)\t\(.context_length // "unknown")\t\(.size // 0)\t\(.size_vram // 0)"'
  elif have python3; then
    python3 -c 'import json, sys
for m in json.load(sys.stdin).get("models", []):
    print(m.get("name"), m.get("context_length", "unknown"), m.get("size", 0), m.get("size_vram", 0), sep="\t")'
  else
    warn "Install jq or python3 to parse Ollama's API responses."
    cat >/dev/null
  fi
}

# JSON object on stdin -> the string value of one top-level field.
json_field() {
  if have jq; then
    jq -r --arg f "$1" '.[$f] // empty'
  elif have python3; then
    python3 -c 'import json, sys
v = json.load(sys.stdin).get(sys.argv[1], "")
print(v if isinstance(v, str) else json.dumps(v))' "$1"
  else
    cat >/dev/null
  fi
}

# Prompt tokens at which Hermes compresses, for a window of $1 tokens.
compression_start() {
  awk -v c="$1" -v t="$threshold" -v f="$compression_floor" \
    'BEGIN { x = int(c * t); if (x < f) x = f; print x }'
}

# Loaded-model line ("name ctx size size_vram") for model $1, empty when not loaded.
loaded_model() {
  curl -fs --max-time 5 "$ollama_root/api/ps" 2>/dev/null | json_models 2>/dev/null \
    | awk -F'\t' -v m="$1" '$1 == m { print; exit }' || true
}

# Show matching lines from a log on stdin and warn when responses were truncated.
scan_log() {
  local source="$1" text truncations
  text="$(cat)"
  if [[ -z "$text" ]]; then
    echo "(no entries)"
    return
  fi
  printf '%s\n' "$text" | grep -iE "$log_pattern" | tail -n "$max_lines" || echo "(no matching lines)"
  truncations="$(printf '%s\n' "$text" | grep -ciE "$truncation_pattern" || true)"
  if is_int "$truncations" && (( truncations > 0 )); then
    warn "$truncations truncated-response line(s) in $source: answers are being cut off."
  fi
}

# Relay helper output: WARN/OK lines become warn/info; FIT/TRAINED set results.
fit_verdict=""
fit_basis=""
trained_ctx=""
relay() {
  local line
  while IFS= read -r line; do
    case "$line" in
      "WARN: "*)    warn "${line#WARN: }" ;;
      "OK: "*)      info "${line#OK: }" ;;
      "FIT: "*)     fit_verdict="${line#FIT: }" ;;
      "BASIS: "*)   fit_basis="${line#BASIS: }" ;;
      "TRAINED: "*) trained_ctx="${line#TRAINED: }" ;;
      *)            printf '%s\n' "$line" ;;
    esac
  done
}

# ---- Ollama helpers ----------------------------------------------------------
# Find the unit that runs Ollama and collect its environment. With "verbose",
# also print which file sets each Ollama variable.
ollama_scope=""
ollama_scope_flags=()
ollama_env_all=""
load_ollama_env() {
  local scope flags env_files env_file
  for scope in system user; do
    flags=()
    [[ "$scope" == "user" ]] && flags=(--user)
    if [[ "$(systemctl "${flags[@]}" show "$ollama_unit" -p LoadState --value 2>/dev/null || true)" == "loaded" ]]; then
      ollama_scope="$scope"
      ollama_scope_flags=("${flags[@]}")
      break
    fi
  done
  if [[ -z "$ollama_scope" ]]; then
    [[ "${1:-}" == "verbose" ]] && note "No $ollama_unit found (system or user). Ollama may run in a container or on another host."
    return
  fi
  if [[ "${1:-}" == "verbose" ]]; then
    note "$ollama_unit runs in $ollama_scope scope. Lines that set Ollama variables, by file:"
    systemctl "${ollama_scope_flags[@]}" cat "$ollama_unit" 2>/dev/null | awk '
      /^# \// { file = substr($0, 3); next }
      /OLLAMA_|^EnvironmentFile=/ { printf "        %s: %s\n", file, $0; found = 1 }
      END { if (!found) print "        (none in the unit files)" }'
  fi
  ollama_env_all="$(systemctl "${ollama_scope_flags[@]}" show "$ollama_unit" -p Environment --value 2>/dev/null || true)"
  env_files="$(systemctl "${ollama_scope_flags[@]}" show "$ollama_unit" -p EnvironmentFiles --value 2>/dev/null || true)"
  while read -r env_file _; do
    env_file="${env_file#-}"
    [[ -n "$env_file" ]] || continue
    if [[ -r "$env_file" ]]; then
      if [[ "${1:-}" == "verbose" ]]; then
        note "EnvironmentFile $env_file:"
        grep -E '^[[:space:]]*OLLAMA_' "$env_file" | sed 's/^/        /' || note "  (no OLLAMA_ lines)"
      fi
      ollama_env_all+=$'\n'"$(grep -E '^[[:space:]]*OLLAMA_' "$env_file" || true)"
    elif [[ "${1:-}" == "verbose" ]]; then
      note "EnvironmentFile $env_file is not readable by $USER; its values are missing below."
    fi
  done <<<"$env_files"
}

# Last assignment of a variable in the collected Ollama environment.
ollama_env() {
  grep -oE "(^|[[:space:]])$1=[^[:space:]]+" <<<"$ollama_env_all" | tail -n 1 \
    | sed -E "s/^[[:space:]]*$1=//; s/^[\"']//; s/[\"']$//" || true
}

# GPU memory as Ollama reported it at startup; amdgpu VRAM size as a fallback.
gpu_total_bytes=0
detect_gpu_total() {
  local line field text f
  line="$(journalctl "${ollama_scope_flags[@]}" -b -u "$ollama_unit" -o cat --no-pager 2>/dev/null \
    | grep 'inference compute' | tail -n 1 || true)"
  field="$(grep -oE 'total="[0-9.]+ [KMGT]iB"' <<<"$line" | head -n 1 || true)"
  if [[ -n "$field" ]]; then
    gpu_total_bytes="$(awk -v t="$field" 'BEGIN {
      split(t, q, "\""); split(q[2], p, " ")
      u = p[2] == "TiB" ? 1024^4 : p[2] == "GiB" ? 1024^3 : p[2] == "MiB" ? 1024^2 : 1024
      printf "%d", p[1] * u }')"
    text="${field#total=\"}"
    note "GPU memory reported by Ollama at startup: ${text%\"}"
    return
  fi
  for f in /sys/class/drm/card*/device/mem_info_vram_total; do
    [[ -r "$f" ]] && gpu_total_bytes=$(( gpu_total_bytes + $(<"$f") ))
  done
  if (( gpu_total_bytes > 0 )); then
    note "Ollama's startup log is not readable; using the amdgpu VRAM size: $(( gpu_total_bytes / 1024**3 )) GiB."
    for f in /sys/class/drm/card*/device/mem_info_gtt_total; do
      [[ -r "$f" ]] && note "GTT (shared memory the GPU may also use): $(( $(<"$f") / 1024**3 )) GiB."
    done
  fi
}

# Memory estimate for model $1 at $2 tokens of context. Prints a report and
# sets fit_verdict (yes, alone, no, unknown) and trained_ctx through relay.
read -r -d '' memory_py <<'PY' || true
import json, math, sys, urllib.request

root, model = sys.argv[1], sys.argv[2]
target, parallel, gpu_total = int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[6])
kv_type = sys.argv[5]
GIB = 1024 ** 3
# Bytes per cached element for each Ollama KV cache type (q8_0/q4_0 include block scales).
KV_BYTES = {"f16": 2.0, "q8_0": 34 / 32, "q4_0": 18 / 32}


def get(path, payload=None):
    data = json.dumps(payload).encode() if payload is not None else None
    req = urllib.request.Request(root + path, data=data,
                                 headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=10) as r:
        return json.load(r)


def gib(n):
    return f"{n / GIB:.1f} GiB"


try:
    loaded = get("/api/ps").get("models", [])
    show = get("/api/show", {"model": model})
    tags = get("/api/tags").get("models", [])
except Exception as e:
    print(f"WARN: Could not query Ollama for the memory estimate: {e}")
    print("FIT: unknown")
    sys.exit(0)

print("Loaded right now:")
if not loaded:
    print("  (nothing)")
others = 0
for m in loaded:
    size, vram = m.get("size", 0), m.get("size_vram", 0)
    pct = 100 * vram / size if size else 0
    print(f"  {m.get('name')}: {gib(size)}, {pct:.0f}% on GPU, context {m.get('context_length', '?')}")
    if size and vram < size:
        print(f"WARN: {m.get('name')} is partly on the CPU ({pct:.0f}% on GPU), which makes it much slower.")
    if m.get("name") != model:
        others += size

info = show.get("model_info", {})
arch = info.get("general.architecture", "")


def meta(key):
    return info.get(f"{arch}.{key}")


trained = meta("context_length")
if trained:
    print(f"TRAINED: {trained}")
weights = next((t.get("size", 0) for t in tags if t.get("name") == model), 0)
print(f"\n{model}: architecture {arch or '?'}, on disk {gib(weights) if weights else '?'}, trained context {trained or '?'}")
if trained and target > trained:
    print(f"WARN: {target} tokens is more than {model} was trained for ({trained}).")

blocks = meta("block_count")
heads = meta("attention.head_count")
kv_heads = meta("attention.head_count_kv") or heads
embedding = meta("embedding_length")
head_dim = embedding // heads if embedding and isinstance(heads, int) and heads else None
key_len = meta("attention.key_length") or head_dim
val_len = meta("attention.value_length") or key_len
interval = meta("full_attention_interval")
self_loaded = next((m for m in loaded if m.get("name") == model and m.get("context_length")), None)
basis = "measured" if self_loaded else "disk"
print(f"BASIS: {basis}")
if not (blocks and kv_heads and key_len and (self_loaded or weights)):
    print("  Not enough metadata for a memory estimate.")
    print("FIT: unknown")
    sys.exit(0)

if isinstance(kv_heads, list):
    heads_total, exact = sum(kv_heads[:blocks]), True
else:
    layers = math.ceil(blocks / interval) if interval else blocks
    heads_total, exact = kv_heads * layers, bool(interval)
per_token = heads_total * (key_len + val_len) * KV_BYTES.get(kv_type, 2.0)
print(f"  KV cache: {per_token / 1024:.0f} KiB per token, {gib(per_token * target * parallel)} at {target} tokens")
if self_loaded:
    # Measured: what Ollama allocated for the model now, plus the extra KV cache
    # the new window needs. More reliable than the on-disk size.
    current, base = int(self_loaded["context_length"]), self_loaded.get("size", 0)
    need = base + per_token * (target - current) * parallel
    print(f"  Uses {gib(base)} now at {current} tokens; needs about {gib(need)} at {target} tokens.")
    if weights > base:
        print(f"  The other {gib(weights - base)} on disk stays in system RAM through mmap (pageable),")
        print("  outside Ollama's GPU allocation.")
else:
    need = weights + per_token * target * parallel
    print(f"  Needs about {gib(need)}: on-disk weights plus KV cache. Load the model once for a")
    print("  measured figure; the on-disk size can differ from what Ollama allocates.")
if not exact:
    print("  (Assumes every layer keeps a KV cache. Hybrid-attention models need less.)")

if not gpu_total:
    print("  GPU memory size unknown: compare the total above with Ollama's 'inference compute' log line.")
    print("FIT: unknown")
elif need <= gpu_total - others:
    print(f"OK: Fits in {gib(gpu_total)} of GPU memory next to what is loaded now ({gib(others)} other models).")
    print("FIT: yes")
elif need <= gpu_total:
    print(f"WARN: Fits in {gib(gpu_total)} of GPU memory on its own, but not next to the {gib(others)} of other models loaded now; Ollama would unload them or push layers to the CPU.")
    print("FIT: alone")
elif basis == "measured":
    print(f"WARN: Does not fit in {gib(gpu_total)} of GPU memory, even on its own; layers would run on the CPU.")
    print("FIT: no")
else:
    # The on-disk size overstates GPU use for models that keep part of their
    # weights in system RAM through mmap, so this is not a verdict.
    print(f"  The on-disk estimate ({gib(need)}) exceeds {gib(gpu_total)} of GPU memory, but models that")
    print("  keep part of their weights in system RAM through mmap need less. Load the model")
    print("  and rerun for a measured figure.")
    print("FIT: no")
PY

memory_estimate() {
  local num_parallel kv_type
  num_parallel="$(ollama_env OLLAMA_NUM_PARALLEL)"
  is_int "$num_parallel" || num_parallel="$default_num_parallel"
  kv_type="$(ollama_env OLLAMA_KV_CACHE_TYPE)"
  kv_type="${kv_type:-$default_kv_cache_type}"
  note "KV cache type $kv_type, $num_parallel parallel slot(s)."
  if ! have python3; then
    note "Install python3 for the memory estimate."
    fit_verdict="unknown"
    return
  fi
  relay < <(python3 -c "$memory_py" "$ollama_root" "$1" "$2" \
              "$num_parallel" "$kv_type" "$gpu_total_bytes" 2>&1 || true)
}

# ---- Common: read the profile ------------------------------------------------
if [[ ! -r "$config" ]]; then
  die "Cannot read $config. Check the profile name or set HERMES_ROOT."
fi

model_name="$(yaml_value "$config" model default)"
provider="$(yaml_value "$config" model provider)"
base_url="$(yaml_value "$config" model base_url)"
context_length="$(yaml_value "$config" model context_length)"
max_tokens="$(yaml_value "$config" model max_tokens)"
threshold="$(yaml_value "$config" compression threshold)"
threshold="${threshold:-$default_compression_threshold}"
ollama_root=""
if [[ "$base_url" =~ 11434|ollama ]]; then
  ollama_root="${base_url%/}"
  ollama_root="${ollama_root%/v1}"
fi

# ---- fix ---------------------------------------------------------------------
run_fix() {
  local target max_out base variant modelfile start room tool hermes_bin
  local backup key expected actual line users pname cfg
  [[ -n "$ollama_root" ]] || die "fix handles Ollama endpoints only; base_url is '${base_url:-unset}'."
  for tool in curl ollama python3 systemctl; do
    have "$tool" || die "$tool is required for fix."
  done
  hermes_bin="${HERMES_BIN:-$(command -v hermes || true)}"
  [[ -n "$hermes_bin" ]] || die "hermes is not on PATH; set HERMES_BIN."

  target="${context_arg:-$fix_context}"
  max_out="${max_tokens_arg:-$fix_max_tokens}"
  is_int "$target" || die "-c must be a number of tokens."
  is_int "$max_out" || die "-m must be a number of tokens."
  base="${base_model_arg:-$(sed -E 's/-[0-9]+k$//' <<<"$model_name")}"
  variant="${base}-$(( target / 1024 ))k"
  modelfile="$modelfile_dir/$(tr ':/' '__' <<<"$variant").Modelfile"
  start="$(compression_start "$target")"
  room=$(( target - start ))

  section "Plan for profile $profile"
  printf '      %-22s %-42s -> %s\n' \
    "Ollama model" "${model_name:-unset}" "$variant" \
    "model.context_length" "${context_length:-unset}" "$target" \
    "model.max_tokens" "${max_tokens:-unset}" "$max_out"
  note "Ollama variant $variant = $base with num_ctx $target, defined in"
  note "$modelfile"
  note "$base stays installed: the variant reuses its files. It is only unloaded from"
  note "GPU memory to make room, unless another running gateway uses it."

  if [[ "$model_name" == "$variant" && "$context_length" == "$target" && "$max_tokens" == "$max_out" ]] \
     && [[ "$(loaded_model "$variant" | cut -f2)" == "$target" ]]; then
    printf '\n'
    info "Already applied: Hermes uses $variant, and Ollama has it loaded with $target tokens."
    return
  fi

  section "Preflight"
  if (( target < min_context )); then
    die "Hermes needs at least $min_context tokens of context; -c $target is too small."
  fi
  if (( room < max_out )); then
    die "With a $target-token window Hermes compresses at $start tokens, leaving $room for answers, less than max_tokens=$max_out. Use a bigger window (-c) or a smaller -m."
  fi
  info "Hermes will compress at $start tokens, leaving $room tokens for answers (max_tokens $max_out)."
  curl -fs --max-time 10 -d "{\"model\":\"$base\"}" "$ollama_root/api/show" >/dev/null \
    || die "Base model $base is not in Ollama at $ollama_root (pass the right one with -b)."
  info "Base model $base is available."

  load_ollama_env quiet
  detect_gpu_total
  memory_estimate "$base" "$target"
  if is_int "$trained_ctx" && (( target > trained_ctx )); then
    die "$base was trained for $trained_ctx tokens; -c $target is beyond that."
  fi
  case "$fit_verdict" in
    yes) ;;
    alone) note "Ollama will have to unload the other models to load $variant." ;;
    no)
      if [[ "$fit_basis" == "measured" ]]; then
        die "$variant would not fit in GPU memory at $target tokens. Try a smaller -c."
      fi
      note "Only an on-disk estimate is available because $base is not loaded. Loading"
      note "$variant below is the real test: the script reports whether it runs fully on the GPU."
      ;;
    *) warn "Could not confirm that $variant fits in GPU memory; check 'ollama ps' after applying." ;;
  esac

  if ! $apply; then
    printf '\nDry run: nothing was changed. Re-run with -y to apply.\n'
    return
  fi

  section "Apply"
  mkdir -p "$modelfile_dir"
  {
    printf '# Generated by %s fix. Change -c/-b there and re-run; do not edit by hand.\n' "${script_path##*/}"
    printf 'FROM %s\n' "$base"
    printf 'PARAMETER num_ctx %s\n' "$target"
  } >"$modelfile"
  info "Wrote $modelfile"

  OLLAMA_HOST="$ollama_root" ollama create "$variant" -f "$modelfile" \
    || die "ollama create failed; Hermes was not changed."
  info "Created Ollama model $variant"

  backup="$config.bak-$(date +%Y%m%dT%H%M%S)"
  cp -p "$config" "$backup"
  info "Backed up $config to $backup"

  declare -A settings=(
    [default]="$variant"
    [context_length]="$target"
    [max_tokens]="$max_out"
  )
  for key in "${!settings[@]}"; do
    "$hermes_bin" -p "$profile" config set "model.$key" "${settings[$key]}" >/dev/null \
      || die "hermes config set model.$key failed. Restore with: cp '$backup' '$config'"
    actual="$(yaml_value "$config" model "$key")"
    expected="${settings[$key]}"
    [[ "$actual" == "$expected" ]] \
      || die "model.$key is '$actual' after setting '$expected'. Restore with: cp '$backup' '$config'"
    info "model.$key = $expected"
  done

  # Unload the base model unless another running gateway uses it.
  users=""
  shopt -s nullglob
  for cfg in "$hermes_root/config.yaml" "$hermes_root"/profiles/*/config.yaml; do
    [[ -r "$cfg" ]] || continue
    if [[ "$(dirname "$cfg")" == "$hermes_root" ]]; then pname="default"; else pname="$(basename "$(dirname "$cfg")")"; fi
    [[ "$pname" == "$profile" ]] && continue
    if [[ "$(yaml_value "$cfg" model default)" == "$base" ]] \
       && [[ "$(systemctl --user is-active "$(profile_unit "$pname")" 2>/dev/null || true)" == "active" ]]; then
      users+=" $pname"
    fi
  done
  shopt -u nullglob
  if [[ -n "$(loaded_model "$base")" ]]; then
    if [[ -n "$users" ]]; then
      note "Leaving $base loaded: the gateway(s) of$users still use it."
    else
      if curl -fs --max-time 60 -d "{\"model\":\"$base\",\"keep_alive\":0}" "$ollama_root/api/generate" >/dev/null; then
        info "Unloaded $base from GPU memory (still installed)."
      else
        warn "Could not unload $base."
      fi
    fi
  fi

  note "Loading $variant (this can take a few minutes)..."
  curl -fs --max-time "$model_load_timeout" -d "{\"model\":\"$variant\"}" "$ollama_root/api/generate" >/dev/null \
    || warn "Loading $variant did not finish within ${model_load_timeout}s."
  line="$(loaded_model "$variant")"
  if [[ -z "$line" ]]; then
    warn "$variant is not loaded yet; check 'ollama ps' in a minute."
  else
    IFS=$'\t' read -r _ actual size size_vram <<<"$line"
    if [[ "$actual" == "$target" ]]; then
      info "$variant is loaded with a $actual-token window."
    else
      warn "$variant is loaded with $actual tokens instead of $target."
    fi
    if is_int "$size" && is_int "$size_vram" && (( size_vram < size )); then
      warn "$variant is partly on the CPU; it will be slow. Unload other models or use a smaller -c."
    fi
  fi

  if [[ "$(systemctl --user show "$unit" -p LoadState --value 2>/dev/null || true)" == "loaded" ]]; then
    if systemctl --user restart "$unit"; then info "Restarted $unit"; else warn "Could not restart $unit."; fi
  fi

  section "Rollback, if needed"
  note "cp '$backup' '$config' && systemctl --user restart $unit"
  note "OLLAMA_HOST=$ollama_root ollama rm $variant"

  printf '\nRe-running check to verify:\n'
  exec "$script_path" check -p "$profile" -s "$since" -n "$max_lines"
}

if [[ "$mode" == "fix" ]]; then
  run_fix
  exit 0
fi

# ---- check -------------------------------------------------------------------
section "Profile"
printf 'profile:     %s\nHERMES_HOME: %s\nconfig:      %s\nunit:        %s\n' \
  "$profile" "$hermes_home" "$config" "$unit"

for block in "${config_blocks[@]}"; do
  section "config.yaml: $block"
  out="$(yaml_block "$config" "$block")"
  if [[ -n "$out" ]]; then printf '%s\n' "$out"; else echo "(not set)"; fi
done

section "Hermes limits"
printf 'model:    %s\nprovider: %s\nbase_url: %s\n\n' \
  "${model_name:-?}" "${provider:-?}" "${base_url:-(provider default)}"

compress_at=""
if [[ -z "$context_length" ]]; then
  warn "model.context_length is not set. Hermes probes the endpoint and falls back to a default when the probe fails."
elif ! is_int "$context_length"; then
  warn "model.context_length='$context_length' is not a plain integer."
else
  compress_at="$(compression_start "$context_length")"
  if (( context_length < min_context )); then
    warn "model.context_length=$context_length is below the ~$min_context tokens Hermes needs."
  else
    info "model.context_length=$context_length"
  fi
  note "Compression starts once a prompt reaches $compress_at tokens: threshold $threshold of the"
  note "window, but never below $compression_floor (Hermes's floor)."
fi

if [[ -n "$max_tokens" ]]; then
  info "model.max_tokens=$max_tokens"
elif [[ "$provider" == "custom" || -n "$base_url" ]]; then
  warn "model.max_tokens is not set. On custom/Ollama endpoints the server decides how long an answer may get."
else
  info "model.max_tokens not set (the provider's default applies)."
fi

if [[ -n "$ollama_root" ]]; then
  section "Ollama server settings ($ollama_unit)"
  load_ollama_env verbose
  note "Effective values:"
  for var in "${ollama_env_vars[@]}"; do
    value="$(ollama_env "$var")"
    printf '        %-26s %s\n' "$var" "${value:-(not set, Ollama default)}"
  done
  env_ctx="$(ollama_env OLLAMA_CONTEXT_LENGTH)"

  section "Ollama context for $model_name"
  if have ollama; then
    OLLAMA_HOST="$ollama_root" ollama ps || true
    echo
  fi

  if ! have curl; then
    warn "curl is not installed, so Ollama's API cannot be queried."
  else
    loaded_ctx="$(loaded_model "$model_name" | cut -f2)"

    modelfile_ctx=""
    show_json="$(curl -fs --max-time 10 -d "{\"model\":\"$model_name\"}" "$ollama_root/api/show" || true)"
    if [[ -n "$show_json" ]]; then
      modelfile_ctx="$(printf '%s' "$show_json" | json_field parameters 2>/dev/null \
        | awk '$1 == "num_ctx" { print $2; exit }' || true)"
    fi
    if is_int "$modelfile_ctx"; then
      info "Modelfile of $model_name sets num_ctx=$modelfile_ctx"
    elif [[ -n "$show_json" ]]; then
      note "Modelfile of $model_name sets no num_ctx."
    else
      note "Could not read the Modelfile of $model_name from $ollama_root/api/show."
    fi

    # Hermes's num_ctx does not reach Ollama over /v1, so the window is: what the
    # model is loaded with now, else its Modelfile num_ctx, else the server default.
    effective_ctx=""
    if is_int "$loaded_ctx"; then
      effective_ctx="$loaded_ctx"; ctx_source="loaded right now"
    elif is_int "$modelfile_ctx"; then
      effective_ctx="$modelfile_ctx"; ctx_source="Modelfile num_ctx; not loaded right now"
    elif is_int "$env_ctx"; then
      effective_ctx="$env_ctx"; ctx_source="OLLAMA_CONTEXT_LENGTH; not loaded right now"
    fi

    if [[ -z "$effective_ctx" ]]; then
      warn "Could not determine the context Ollama gives $model_name. Send one message through Hermes, then rerun."
    else
      info "Ollama context for $model_name: $effective_ctx tokens ($ctx_source)."

      if is_int "$context_length" && (( context_length > effective_ctx )); then
        warn "Hermes assumes $context_length tokens, but Ollama gives $model_name only $effective_ctx."
        note "Ollama silently drops the oldest part of any prompt longer than that."
      fi

      if is_int "$compress_at"; then
        if (( compress_at >= effective_ctx )); then
          warn "Hermes compresses at $compress_at tokens, but Ollama's window is $effective_ctx: compression never triggers."
          note "Prompts fill Ollama's window, the oldest part is dropped, and answers get cut off."
        else
          output_room=$(( effective_ctx - compress_at ))
          needed_room="${max_tokens:-$min_output_room}"
          is_int "$needed_room" || needed_room="$min_output_room"
          if (( output_room < needed_room )); then
            warn "At the compression point ($compress_at tokens) only $output_room of Ollama's $effective_ctx tokens remain for the answer (want >= $needed_room)."
          else
            info "At the compression point ($compress_at tokens), $output_room tokens remain for the answer."
          fi
        fi
      fi

      if (( effective_ctx < min_context )); then
        warn "Ollama's context for $model_name ($effective_ctx) is below the ~$min_context tokens Hermes needs."
      fi
      if (( effective_ctx < compression_floor + min_output_room )); then
        note "To fix: '${script_path##*/} fix -p $profile' (dry run first) gives the model a $fix_context-token window."
      fi
    fi

    target_ctx="${context_arg:-$context_length}"
    is_int "$target_ctx" || target_ctx="$min_context"
    section "GPU memory for $model_name at $target_ctx tokens"
    detect_gpu_total
    memory_estimate "$model_name" "$target_ctx"
  fi
fi

# ---- System memory -----------------------------------------------------------
section "System memory"
if [[ -r /proc/meminfo ]]; then
  awk '/^(MemTotal|MemAvailable|SwapTotal|SwapFree):/ { printf "      %-14s %6.1f GiB\n", $1, $2 / 1048576 }' /proc/meminfo
  mem_available_kib="$(awk '/^MemAvailable:/ { print $2 }' /proc/meminfo)"
  if is_int "$mem_available_kib" && (( mem_available_kib < min_available_gib * 1048576 )); then
    warn "Less than $min_available_gib GiB of system memory is available; the OS, Honcho and mmap'd model data compete for it."
  fi
fi
if [[ -r /proc/pressure/memory ]]; then
  note "Memory pressure (PSI): $(head -n 1 /proc/pressure/memory)"
fi

# ---- Other Hermes profiles ---------------------------------------------------
section "Hermes profiles in $hermes_root"
shopt -s nullglob
profile_configs=("$hermes_root/config.yaml" "$hermes_root"/profiles/*/config.yaml)
shopt -u nullglob
for cfg in "${profile_configs[@]}"; do
  [[ -r "$cfg" ]] || continue
  dir="$(dirname "$cfg")"
  if [[ "$dir" == "$hermes_root" ]]; then pname="default"; else pname="$(basename "$dir")"; fi
  pstate="$(systemctl --user is-active "$(profile_unit "$pname")" 2>/dev/null || true)"
  pmodel="$(yaml_value "$cfg" model default)"
  pctx="$(yaml_value "$cfg" model context_length)"
  printf '  %-16s gateway %-10s model %s (context_length %s)\n' "$pname" "${pstate:-unknown}" \
    "${pmodel:-unset}" "${pctx:-unset}"
done
note "Profiles with an active gateway whose models share one Ollama compete for GPU memory."

# ---- Is config.yaml version-controlled? --------------------------------------
section "Is $config version-controlled?"
real_config="$(readlink -f "$config")"
if [[ "$real_config" != "$config" ]]; then
  note "It is a symlink to $real_config"
fi
config_repo=""
if have git; then
  config_repo="$(git -C "$(dirname "$real_config")" rev-parse --show-toplevel 2>/dev/null || true)"
fi
if [[ -z "$config_repo" ]]; then
  note "Not inside a git repository: Hermes owns it as plain state."
elif git -C "$config_repo" ls-files --error-unmatch "$real_config" >/dev/null 2>&1; then
  info "Tracked in the git repository $config_repo"
else
  note "Inside the git repository $config_repo, but not tracked."
fi

# ---- Logs --------------------------------------------------------------------
# Process substitution (not a pipe) keeps scan_log in this shell, so its
# warnings count toward the summary.
section "Gateway log: $unit (since $since)"
if have journalctl; then
  # journalctl prints "-- No entries --" style markers; drop them.
  scan_log "the gateway log since $since" < <(
    journalctl --user -u "$unit" --since "$since" --no-pager -o short-iso 2>/dev/null \
      | grep -v '^-- ' || true
  )
else
  echo "(journalctl not available)"
fi

section "Hermes log files: $hermes_home/logs"
shopt -s nullglob
log_files=("$hermes_home"/logs/*.log)
shopt -u nullglob
if (( ${#log_files[@]} > 0 )); then
  scan_log "$hermes_home/logs" < <(
    grep -iEH "$log_pattern|$truncation_pattern" "${log_files[@]}" || true
  )
else
  echo "(no log files)"
fi

# ---- Summary -----------------------------------------------------------------
section "Summary"
if (( warnings == 0 )); then
  echo "No problems found."
else
  echo "$warnings warning(s). See the WARN lines above."
fi
