#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091 # only present where Nix is installed
source "$HOME/.nix-profile/etc/profile.d/nix.sh" 2>/dev/null || true
# shellcheck disable=SC1091
source /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh 2>/dev/null || true

HONCHO_DIR="/home/tgif/Git/dotfiles/environments/honcho"
cd "$HONCHO_DIR"
exec "$HONCHO_DIR/.venv/bin/fastapi" run src/main.py --port 8000
