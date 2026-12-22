#!/usr/bin/env bash
set -euo pipefail

echo "Starting Hermes config setup"

HERMES_PROFILES="$HOME/.hermes/profiles"
HERMES_SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# Opt-in: the gateway (Telegram/Slack) belongs to one account only, and
# agent-dispatch installs the agents account's gateway itself.
HERMES_GATEWAY="${HERMES_GATEWAY:-false}"

# ---------------------------------------------------------------------------
# Backends. Override from the environment; Gufo listens on IPv4 loopback only,
# so its default uses 127.0.0.1 rather than localhost.
# ---------------------------------------------------------------------------

# Two Gufo servers (environments/gufo) serve the same model:
#   gufo         gufo-inkling, port 8081: architect, gateway and coder
#   gufo-review  gufo-inkling-review, port 8082: qa and investigator
# Each one is the other's fallback, so work continues when one server is down.
GUFO_URL="${GUFO_URL:-http://127.0.0.1:8081/v1}"
GUFO_REVIEW_URL="${GUFO_REVIEW_URL:-http://127.0.0.1:8082/v1}"
# Qwen 4, for the art director. systemd starts it on the first request and
# stops it when it is idle (agent-dispatch config, server 003, on-demand).
GUFO_LARGE_URL="${GUFO_LARGE_URL:-http://127.0.0.1:8083/v1}"

declare -A BACKEND_URL=(
  [gufo]="$GUFO_URL"
  [gufo-review]="$GUFO_REVIEW_URL"
  [gufo-large]="$GUFO_LARGE_URL"
)
# Gufo ignores API keys; the key is a non-empty placeholder.
declare -A BACKEND_API_KEY=(
  [gufo]=unused
  [gufo-review]=unused
  [gufo-large]=unused
)
# Removes a key from profiles on a backend it belongs to.
declare -A BACKEND_STALE_KEYS=(
  [gufo]="model.ollama_num_ctx"
  [gufo-review]="model.ollama_num_ctx"
  [gufo-large]="model.ollama_num_ctx"
)

# Backends whose model reads images. Both Gufo servers load Inkling's vision
# projector (`vision = true` in environments/gufo/flake.nix), so Hermes sends
# attached images to the model as image parts and vision_analyze uses it.
# Keep in step with the flake: a backend listed here without --mmproj fails
# every image turn. Profiles on a backend not listed get supports_vision unset.
declare -A BACKEND_VISION=(
  [gufo]=true
  [gufo-review]=true
  [gufo-large]=true
)

# Hermes-level retries against the primary before switching to the fallback.
# Hermes default is 3; 1 fails over quickly when a local server is down. The
# next turn tries the primary again.
API_MAX_RETRIES="${API_MAX_RETRIES:-1}"

# Keys the Hermes runtime reads but `config set` does not list, so it warns
# about them. resolve_reasoning_config reads agent.reasoning_effort.
declare -A UNLISTED_KEYS=(
  [agent.reasoning_effort]=1
)
# Keys earlier versions of this script set that Hermes no longer reads,
# removed from every profile (space-separated). Title generation now reads
# auxiliary.title_generation, whose default provider "auto" tries the
# profile's own model first; delegation.timeout became child_timeout_seconds.
RETIRED_KEYS="auxiliary.title delegation.timeout"

# ---------------------------------------------------------------------------
# Helpers
# ---------------------------------------------------------------------------

config_set() {
  local profile="$1"
  local key="$2"
  local value="$3"
  local force=()
  if [[ -v UNLISTED_KEYS[$key] ]]; then
    force=(--force)
  fi
  hermes -p "$profile" config set "${force[@]}" "$key" "$value"
  echo "  [${profile}] ${key} = ${value}"
}

# Removes a key; a key that is already absent is fine, any other error is not.
config_unset() {
  local profile="$1"
  local key="$2"
  local output
  if output="$(hermes -p "$profile" config unset "$key" 2>&1)"; then
    echo "  [${profile}] ${key} unset"
  elif [[ "$output" != *"Config key not set"* ]]; then
    printf '%s\n' "$output" >&2
    return 1
  fi
}

ensure_profile() {
  local profile="$1"
  if [[ ! -d "$HERMES_PROFILES/$profile" ]]; then
    echo "Creating profile: $profile"
    hermes profile create "$profile"
  else
    echo "Profile exists: $profile"
  fi
}

profile_url() {
  local profile="$1"
  printf '%s' "${BACKEND_URL[${PROFILE_BACKEND[$profile]}]}"
}

# The profile's fallback chain as a JSON list (config set parses it as YAML):
# the same model on the PROFILE_FALLBACK backend. Empty list without one.
profile_fallbacks() {
  local profile="$1"
  if [[ ! -v PROFILE_FALLBACK[$profile] ]]; then
    printf '[]'
    return
  fi
  local backend="${PROFILE_FALLBACK[$profile]}"
  printf '[{"provider": "custom", "model": "%s", "base_url": "%s", "api_key": "%s"}]' \
    "${PROFILE_MODELS[$profile]}" "${BACKEND_URL[$backend]}" "${BACKEND_API_KEY[$backend]}"
}

# ---------------------------------------------------------------------------
# Profiles
# ---------------------------------------------------------------------------

# Which backend serves each profile. Building (architect, gateway, coder,
# gamedesigner, graphicsdesigner) and review (qa, investigator) run on separate Gufo servers,
# so neither group waits for the other's sessions.
declare -A PROFILE_BACKEND=(
  [architect]=gufo
  [gateway]=gufo
  [coder]=gufo
  [gamedesigner]=gufo
  [graphicsdesigner]=gufo
  [qa]=gufo-review
  [investigator]=gufo-review
  [assetqa]=gufo-review
  [artdirector]=gufo-large
)
# The backend a profile switches to when its own fails. It must serve the same
# model at the same context (see PROFILE_CONTEXT). The art director has none:
# no other server has its model, and a silent change of model is not wanted.
declare -A PROFILE_FALLBACK=(
  [architect]=gufo-review
  [gateway]=gufo-review
  [coder]=gufo-review
  [gamedesigner]=gufo-review
  [graphicsdesigner]=gufo-review
  [qa]=gufo
  [investigator]=gufo
  [assetqa]=gufo
)
# Gufo serves its model ID as-is.
declare -A PROFILE_MODELS=(
  [architect]="inkling-2-mini"
  [gateway]="inkling-2-mini"
  [coder]="inkling-2-mini"
  [gamedesigner]="inkling-2-mini"
  [graphicsdesigner]="inkling-2-mini"
  [qa]="inkling-2-mini"
  [investigator]="inkling-2-mini"
  [assetqa]="inkling-2-mini"
  [artdirector]="qwen4-35b-a3b-q4"
)
# PROFILE_CONTEXT must equal the window the backends really serve: the
# context of both Gufo profiles in environments/gufo/flake.nix. A larger
# context_length lets a conversation outgrow the model's window and the
# run dies ("request too large").
declare -A PROFILE_CONTEXT=(
  [architect]=131072
  [gateway]=131072
  [coder]=131072
  [gamedesigner]=131072
  [graphicsdesigner]=131072
  [qa]=131072
  [investigator]=131072
  [assetqa]=131072
  [artdirector]=131072
)
# Optional per profile: profiles without an entry keep Hermes' default.
declare -A PROFILE_MAX_TOKENS=(
  [architect]=16384
  [gateway]=16384
  [coder]=16384
  [gamedesigner]=16384
  [graphicsdesigner]=16384
  [artdirector]=16384
)
declare -A PROFILE_REASONING=(
  [architect]=xhigh
  [gateway]=xhigh
  [coder]=medium
  [gamedesigner]=xhigh
  [graphicsdesigner]=medium
  [artdirector]=high
  [assetqa]=medium
)

for profile in "${!PROFILE_MODELS[@]}"; do
  ensure_profile "$profile"
done

# ---------------------------------------------------------------------------
# Model config: each profile on its own backend
# ---------------------------------------------------------------------------

for profile in "${!PROFILE_MODELS[@]}"; do
  echo "Configuring model for: $profile (${PROFILE_BACKEND[$profile]})"
  config_set "$profile" model.provider       custom
  config_set "$profile" model.base_url       "$(profile_url "$profile")"
  config_set "$profile" model.default        "${PROFILE_MODELS[$profile]}"
  config_set "$profile" model.api_key        "${BACKEND_API_KEY[${PROFILE_BACKEND[$profile]}]}"
  config_set "$profile" model.context_length "${PROFILE_CONTEXT[$profile]}"
  if [[ -v PROFILE_MAX_TOKENS[$profile] ]]; then
    config_set "$profile" model.max_tokens "${PROFILE_MAX_TOKENS[$profile]}"
  fi
  if [[ -v PROFILE_REASONING[$profile] ]]; then
    config_set "$profile" agent.reasoning_effort "${PROFILE_REASONING[$profile]}"
  fi
  # The fallback backend serves the same model, so one flag covers both.
  if [[ -v BACKEND_VISION[${PROFILE_BACKEND[$profile]}] ]]; then
    config_set "$profile" model.supports_vision "${BACKEND_VISION[${PROFILE_BACKEND[$profile]}]}"
  else
    config_unset "$profile" model.supports_vision
  fi
  config_set "$profile" fallback_providers    "$(profile_fallbacks "$profile")"
  config_set "$profile" agent.api_max_retries "$API_MAX_RETRIES"
  read -ra stale_keys <<< "$RETIRED_KEYS ${BACKEND_STALE_KEYS[${PROFILE_BACKEND[$profile]}]}"
  for key in "${stale_keys[@]}"; do
    config_unset "$profile" "$key"
  done
done

# ---------------------------------------------------------------------------
# Gateway: orchestrator role (exact copy of architect)
# ---------------------------------------------------------------------------

echo "Configuring delegation for: gateway"
config_set gateway delegation.provider               custom
config_set gateway delegation.base_url               "$(profile_url gateway)"
config_set gateway delegation.fallback_providers     "$(profile_fallbacks gateway)"
config_set gateway delegation.max_iterations         100
config_set gateway delegation.max_concurrent_children 3
config_set gateway delegation.max_spawn_depth        2
config_set gateway delegation.subagent_auto_approve  false

# ---------------------------------------------------------------------------
# Game Designer: orchestrator role (exact copy of gateway)
# ---------------------------------------------------------------------------

echo "Configuring delegation for: gamedesigner"
config_set gamedesigner delegation.provider               custom
config_set gamedesigner delegation.base_url               "$(profile_url gamedesigner)"
config_set gamedesigner delegation.fallback_providers     "$(profile_fallbacks gamedesigner)"
config_set gamedesigner delegation.max_iterations         100
config_set gamedesigner delegation.max_concurrent_children 3
config_set gamedesigner delegation.max_spawn_depth        2
config_set gamedesigner delegation.subagent_auto_approve  false

# ---------------------------------------------------------------------------
# Architect: orchestrator role
# ---------------------------------------------------------------------------

# Children run pinned to delegation.base_url, and a pinned child gets no
# fallback unless delegation.fallback_providers declares one, so each
# delegator below gives its children the same chain as itself.

echo "Configuring delegation for: architect"
config_set architect delegation.provider               custom
config_set architect delegation.base_url               "$(profile_url architect)"
config_set architect delegation.fallback_providers     "$(profile_fallbacks architect)"
config_set architect delegation.max_iterations         100
config_set architect delegation.max_concurrent_children 3
config_set architect delegation.max_spawn_depth        2
config_set architect delegation.subagent_auto_approve  false

# ---------------------------------------------------------------------------
# Coder: leaf delegator
# ---------------------------------------------------------------------------

echo "Configuring delegation for: coder"
config_set coder delegation.provider               custom
config_set coder delegation.base_url               "$(profile_url coder)"
config_set coder delegation.fallback_providers     "$(profile_fallbacks coder)"
config_set coder delegation.max_spawn_depth        1
config_set coder delegation.max_concurrent_children 2

# ---------------------------------------------------------------------------
# Graphics Designer: leaf delegator. Its tools (Blender, ImageMagick,
# Inkscape) come from agentTools in flake.nix, not from this config.
# ---------------------------------------------------------------------------

echo "Configuring delegation for: graphicsdesigner"
config_set graphicsdesigner delegation.provider               custom
config_set graphicsdesigner delegation.base_url               "$(profile_url graphicsdesigner)"
config_set graphicsdesigner delegation.fallback_providers     "$(profile_fallbacks graphicsdesigner)"
config_set graphicsdesigner delegation.max_spawn_depth        1
config_set graphicsdesigner delegation.max_concurrent_children 2

# ---------------------------------------------------------------------------
# QA: leaf delegator
# ---------------------------------------------------------------------------

echo "Configuring delegation for: qa"
config_set qa delegation.provider               custom
config_set qa delegation.base_url               "$(profile_url qa)"
config_set qa delegation.fallback_providers     "$(profile_fallbacks qa)"
config_set qa delegation.max_spawn_depth        1
config_set qa delegation.max_concurrent_children 2

# ---------------------------------------------------------------------------
# Art Director (building server) and Asset QA (review server): leaf
# delegators. Both are sessions on the existing Gufo servers, never a new
# server: the unified memory pool has no room for one. Tools: agentTools in flake.nix.
# ---------------------------------------------------------------------------

for profile in artdirector assetqa; do
  echo "Configuring delegation for: $profile"
  config_set "$profile" delegation.provider               custom
  config_set "$profile" delegation.base_url               "$(profile_url "$profile")"
  config_set "$profile" delegation.fallback_providers     "$(profile_fallbacks "$profile")"
  config_set "$profile" delegation.max_spawn_depth        1
  config_set "$profile" delegation.max_concurrent_children 1
done

# ---------------------------------------------------------------------------
# Consul MCP: every profile. Token resolution and storage: see the script.
# Skips with a warning when no token is available.
# ---------------------------------------------------------------------------

echo "Attaching Consul MCP to all profiles"
bash "$HERMES_SCRIPT_DIR/hermes-mcp-setup.sh"

# ---------------------------------------------------------------------------
# Gateway systemd user unit: architect profile
# Installed only with HERMES_GATEWAY=true. agent-dispatch installs its runtime
# user's gateway itself (task hermes:gateway), with a bot-token guard.
# ---------------------------------------------------------------------------

if [[ "$HERMES_GATEWAY" == true ]]; then
  echo "Installing gateway user unit"
  bash "$HERMES_SCRIPT_DIR/hermes-gateway-setup.sh" --profile architect
else
  echo "Skipping gateway install (HERMES_GATEWAY=$HERMES_GATEWAY)"
fi

# ---------------------------------------------------------------------------
# Execute skills-setup to link skills directories
# ---------------------------------------------------------------------------

echo "Running skills setup"
bash "$HERMES_SCRIPT_DIR/hermes-skills-setup.sh"

# ---------------------------------------------------------------------------
# Execute agent-setup to link agent .md files
# ---------------------------------------------------------------------------

echo "Running agent .md setup"
bash "$HERMES_SCRIPT_DIR/agent-setup.sh"
echo "  Agent .md files linked"

# ---------------------------------------------------------------------------
# Done
# ---------------------------------------------------------------------------

echo ""
echo "Hermes config setup complete."
echo "Messaging (Telegram/Slack) stays manual and belongs to ONE account only:"
echo "  hermes -p architect gateway setup, then: scripts/hermes-gateway-setup.sh"
