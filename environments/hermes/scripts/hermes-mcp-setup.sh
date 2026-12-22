#!/usr/bin/env bash
# hermes-mcp-setup.sh: attach the Consul MCP server to every Hermes profile
# of the CURRENT account. Agents spawned by agent-dispatch coordinate only
# through it: without it the architect cannot create tasks.
#
# The token never enters argv or config.yaml. config.yaml gets
#   Authorization: Bearer ${CONSUL_MCP_TOKEN}
# (Hermes interpolates ${VAR} in MCP config), and the token itself goes into
# each profile's .env, mode 0600.
#
# Token sources, first hit wins:
#   1. $CONSUL_MCP_TOKEN
#   2. $CONSUL_MCP_TOKEN_FILE        raw token, or an env file (KEY=VALUE)
#   3. /etc/agent-dispatch/dispatch.env  (AGENT_DISPATCH_MCP_TOKEN; readable
#                                        by the agent-dispatch runtime group)
#   4. pass "$CONSUL_MCP_PASS"       (default consul/mcp-auth-token)
# No token found: skip with a warning and exit 0, or exit 1 with --require.
#
# Usage: scripts/hermes-mcp-setup.sh [--profiles "architect coder"] [--require]
#   CONSUL_MCP_URL   (default http://localhost:8080/mcp)
#   CONSUL_MCP_NAME  server key in config.yaml (default consul-mcp)
#   HERMES_ROOT      (default ~/.hermes)
#
# Every profile also gets mcp_servers.<name>.tools.exclude set to
# DISPATCHER_ONLY_TOOLS: the registry writes belong to agent-dispatch alone,
# and one stray agent_register from an agent would rewrite a host's agent set.

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
  echo "refusing to run as root; run as the account that owns the profiles" >&2
  exit 1
fi

MCP_URL="${CONSUL_MCP_URL:-http://localhost:8080/mcp}"
MCP_NAME="${CONSUL_MCP_NAME:-consul-mcp}"
HERMES_ROOT="${HERMES_ROOT:-$HOME/.hermes}"
DISPATCH_ENV=/etc/agent-dispatch/dispatch.env
TOKEN_VAR=CONSUL_MCP_TOKEN
DISPATCHER_ONLY_TOOLS='["agent_register", "host_register"]'
PROFILES=""
REQUIRE=0

while [ $# -gt 0 ]; do
  case "$1" in
    --profiles) PROFILES="$2"; shift 2 ;;
    --require) REQUIRE=1; shift ;;
    -h|--help) sed -n '2,27p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

# Value of the first KEY=... line for any of the given keys, or the first
# non-empty line when the file has no assignments (a raw token file).
read_token_file() {
  local file="$1"; shift
  local key line
  for key in "$@"; do
    line=$(grep -m1 "^${key}=" "$file" 2>/dev/null || true)
    if [ -n "$line" ]; then printf '%s' "${line#*=}"; return; fi
  done
  if ! grep -q '=' "$file"; then grep -m1 . "$file" || true; fi
}

token="${CONSUL_MCP_TOKEN:-}"
source_desc="\$CONSUL_MCP_TOKEN"
if [ -z "$token" ] && [ -n "${CONSUL_MCP_TOKEN_FILE:-}" ]; then
  token=$(read_token_file "$CONSUL_MCP_TOKEN_FILE" CONSUL_MCP_TOKEN AGENT_DISPATCH_MCP_TOKEN)
  source_desc="$CONSUL_MCP_TOKEN_FILE"
fi
if [ -z "$token" ] && [ -r "$DISPATCH_ENV" ]; then
  token=$(read_token_file "$DISPATCH_ENV" AGENT_DISPATCH_MCP_TOKEN)
  source_desc="$DISPATCH_ENV"
fi
if [ -z "$token" ] && command -v pass >/dev/null 2>&1; then
  token=$(pass show "${CONSUL_MCP_PASS:-consul/mcp-auth-token}" 2>/dev/null | head -n 1 || true)
  source_desc="pass ${CONSUL_MCP_PASS:-consul/mcp-auth-token}"
fi
token=$(printf '%s' "$token" | tr -d '\r\n' | sed -e 's/^"//' -e 's/"$//')

if [ -z "$token" ]; then
  echo "no Consul MCP token found (set CONSUL_MCP_TOKEN or CONSUL_MCP_TOKEN_FILE); skipping MCP setup" >&2
  [ "$REQUIRE" -eq 1 ] && exit 1
  exit 0
fi

if [ -z "$PROFILES" ]; then
  PROFILES=$(find "$HERMES_ROOT/profiles" -mindepth 1 -maxdepth 1 -type d -printf '%f ' 2>/dev/null || true)
fi
if [ -z "$PROFILES" ]; then
  echo "no profiles under $HERMES_ROOT/profiles" >&2
  exit 1
fi

# Replace KEY in an env file without the value touching argv (printf is a
# builtin). mktemp creates the file 0600 in the same directory, so the mv
# is atomic and the file never exists with wider permissions.
set_env_var() {
  local file="$1" key="$2" value="$3" tmp
  tmp=$(mktemp "$(dirname "$file")/.env.XXXXXX")
  if [ -f "$file" ]; then
    grep -v "^${key}=" "$file" > "$tmp" || true
  fi
  printf '%s=%s\n' "$key" "$value" >> "$tmp"
  chmod 600 "$tmp"
  mv -f "$tmp" "$file"
}

echo "attaching $MCP_NAME ($MCP_URL) to: $PROFILES (token from $source_desc)"
for p in $PROFILES; do
  dir="$HERMES_ROOT/profiles/$p"
  [ -d "$dir" ] || { echo "  [$p] no such profile, skipping" >&2; continue; }
  hermes -p "$p" config set "mcp_servers.$MCP_NAME.url" "$MCP_URL" </dev/null >/dev/null
  # Single quotes: the literal ${...} reference goes into config.yaml.
  # shellcheck disable=SC2016
  hermes -p "$p" config set "mcp_servers.$MCP_NAME.headers.Authorization" 'Bearer ${'"$TOKEN_VAR"'}' </dev/null >/dev/null
  hermes -p "$p" config set "mcp_servers.$MCP_NAME.enabled" true </dev/null >/dev/null
  hermes -p "$p" config set "mcp_servers.$MCP_NAME.tools.exclude" "$DISPATCHER_ONLY_TOOLS" </dev/null >/dev/null
  set_env_var "$dir/.env" "$TOKEN_VAR" "$token"
  echo "  [$p] $MCP_NAME attached"
done
