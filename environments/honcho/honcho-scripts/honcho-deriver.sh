#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091 # only present where Nix is installed
source "$HOME/.nix-profile/etc/profile.d/nix.sh" 2>/dev/null || true
# shellcheck disable=SC1091
source /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh 2>/dev/null || true

# @HONCHO_DIR@ is replaced by the checkout path when `task systemd:scripts`
# installs this file; set HONCHO_DIR in the unit's environment to override.
HONCHO_DIR="${HONCHO_DIR:-@HONCHO_DIR@}"
if [ ! -d "$HONCHO_DIR/.venv" ]; then
  echo "honcho: $HONCHO_DIR/.venv not found; run 'task systemd:scripts' from the honcho environment of the dotfiles checkout" >&2
  exit 1
fi
cd "$HONCHO_DIR"
exec "$HONCHO_DIR/.venv/bin/python" -m src.deriver
