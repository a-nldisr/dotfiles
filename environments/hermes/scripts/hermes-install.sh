#!/usr/bin/env bash
# hermes-install.sh: build the pinned Hermes from this flake for the CURRENT
# account and put it on a stable path. Same layout for every account (you,
# the agent-dispatch runtime user):
#
#   ~/.local/state/hermes-agent   out-link = GC root of the pinned build
#   ~/.local/bin/hermes           symlink into it; gateway units and PATH use this
#
# The launcher path never changes across upgrades: rerunning this script
# repoints the out-link, and everything that calls ~/.local/bin/hermes
# (shell, gateway drop-in, agent-dispatch) follows. Idempotent.
#
# Usage: scripts/hermes-install.sh
#   HERMES_OUT_LINK / HERMES_BIN_DIR override the two paths above.

set -euo pipefail

if [ "$(id -u)" -eq 0 ]; then
  echo "refusing to run as root; run as the account that will use hermes" >&2
  exit 1
fi

ENV_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_LINK="${HERMES_OUT_LINK:-$HOME/.local/state/hermes-agent}"
BIN_DIR="${HERMES_BIN_DIR:-$HOME/.local/bin}"

if ! command -v nix >/dev/null 2>&1; then
  echo "nix not found on PATH" >&2
  exit 1
fi

mkdir -p "$BIN_DIR" "$(dirname "$OUT_LINK")"
echo "building hermes from $ENV_DIR for $(id -un)"
nix --extra-experimental-features 'nix-command flakes' \
  build "$ENV_DIR#default" --out-link "$OUT_LINK"
ln -sfn "$OUT_LINK/bin/hermes" "$BIN_DIR/hermes"

echo "hermes: $BIN_DIR/hermes -> $(readlink -f "$BIN_DIR/hermes")"
version=$("$BIN_DIR/hermes" --version </dev/null 2>&1)
printf '%s\n' "$version" | grep -m1 -i 'hermes agent' || printf '%s\n' "${version%%$'\n'*}"

case ":$PATH:" in
  *":$BIN_DIR:"*) ;;
  *) echo "note: $BIN_DIR is not on PATH; add it in your shell rc" >&2 ;;
esac
