#!/usr/bin/env bash
# setup-hermes-godot-mcp.sh: attach the godot-mcp server to Hermes profiles
# of the CURRENT account, the same way dotfiles' hermes-mcp-setup.sh attaches
# Consul MCP (hermes -p <profile> config set ...). See docs/hermes-godot-mcp.md.
#
# Usage: ./setup-hermes-godot-mcp.sh [--profiles "coder architect"] [--outlink]
#                                    [--project DIR] [--log-level LEVEL]
#   --profiles   profiles to configure (default: every ~/.hermes/profiles/*)
#   --outlink    build godot-mcp once to ~/.local/state/godot-mcp (GC root) and
#                run that binary directly, instead of `nix run` on every start.
#                Use this for the systemd gateway or when nix isn't on PATH.
#   --project    Godot project dir (default /opt/Git/shipping)
#   --log-level  GODOT_MCP_LOG_LEVEL (default info; debug for troubleshooting)
#   HERMES_ROOT  (default ~/.hermes)

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
  echo "refusing to run as root; run as the account that owns the profiles" >&2
  exit 1
fi

FLAKE_REF="path:/opt/Git/godot#godot-mcp"
OUT_LINK="$HOME/.local/state/godot-mcp"
HERMES_ROOT="${HERMES_ROOT:-$HOME/.hermes}"
NAME=godot
PROJECT=/opt/Git/shipping
LOG_LEVEL=info
PROFILES=""
USE_OUTLINK=0

while [ $# -gt 0 ]; do
  case "$1" in
    --profiles) PROFILES="$2"; shift 2 ;;
    --outlink) USE_OUTLINK=1; shift ;;
    --project) PROJECT="$2"; shift 2 ;;
    --log-level) LOG_LEVEL="$2"; shift 2 ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "unknown argument: $1" >&2; exit 2 ;;
  esac
done

command -v hermes >/dev/null 2>&1 || { echo "hermes not on PATH (dotfiles: task install)" >&2; exit 1; }
[ -f "$PROJECT/project.godot" ] || { echo "no project.godot in $PROJECT" >&2; exit 1; }
[ -f "$PROJECT/addons/godot_mcp_bridge/plugin.cfg" ] \
  || echo "WARNING: bridge addon missing in $PROJECT (run setup-godot-mcp.sh); editor tools won't work" >&2

if [ "$USE_OUTLINK" -eq 1 ]; then
  echo "building $FLAKE_REF -> $OUT_LINK"
  mkdir -p "$(dirname "$OUT_LINK")"
  nix build "$FLAKE_REF" --out-link "$OUT_LINK"
  COMMAND="$OUT_LINK/bin/godot-mcp"
  ARGS='[]'
else
  COMMAND=nix
  ARGS='["run", "'"$FLAKE_REF"'"]'
fi

if [ -z "$PROFILES" ]; then
  PROFILES=$(find "$HERMES_ROOT/profiles" -mindepth 1 -maxdepth 1 -type d -printf '%f ' 2>/dev/null || true)
fi
[ -n "$PROFILES" ] || { echo "no profiles under $HERMES_ROOT/profiles" >&2; exit 1; }

set_key() { hermes -p "$1" config set "mcp_servers.$NAME.$2" "$3" </dev/null >/dev/null; }

echo "attaching $NAME ($COMMAND) for project $PROJECT to: $PROFILES"
for p in $PROFILES; do
  [ -d "$HERMES_ROOT/profiles/$p" ] || { echo "  [$p] no such profile, skipping" >&2; continue; }
  set_key "$p" command "$COMMAND"
  set_key "$p" args "$ARGS"
  set_key "$p" cwd "$PROJECT"
  set_key "$p" env.GODOT_MCP_PROJECT "$PROJECT"
  set_key "$p" env.GODOT_MCP_LOG_LEVEL "$LOG_LEVEL"
  # Hermes passes only PATH/HOME/USER/LANG/LC_ALL/TERM/SHELL/TMPDIR/XDG_* to
  # stdio servers; forward the display vars so run_project can open a window.
  # Single quotes: the literal ${...} goes into config.yaml and is resolved at
  # connect time (an unset var is simply dropped).
  # shellcheck disable=SC2016
  set_key "$p" env.DISPLAY '${DISPLAY}'
  # shellcheck disable=SC2016
  set_key "$p" env.WAYLAND_DISPLAY '${WAYLAND_DISPLAY}'
  set_key "$p" connect_timeout 120   # first `nix run` evaluates the flake
  set_key "$p" timeout 660           # > godot-mcp long-timeout (10m) for exports/imports
  set_key "$p" enabled true
  echo "  [$p] $NAME attached"
done

echo
echo "verify: hermes -p <profile> mcp test $NAME"
