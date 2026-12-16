#!/usr/bin/env bash
set -euo pipefail

# shellcheck disable=SC1091 # only present where Nix is installed
source "$HOME/.nix-profile/etc/profile.d/nix.sh" 2>/dev/null || true
# shellcheck disable=SC1091
source /nix/var/nix/profiles/default/etc/profile.d/nix-daemon.sh 2>/dev/null || true

PGDATA="${PGDATA:-/var/lib/honcho/pgdata}"
PG_LOG="$PGDATA/pg.log"

case "${1:-}" in
  start)  exec "$(which pg_ctl)" start -D "$PGDATA" -l "$PG_LOG" -w ;;
  stop)   exec "$(which pg_ctl)" stop -D "$PGDATA" -m fast ;;
  reload) exec "$(which pg_ctl)" reload -D "$PGDATA" ;;
  *)      echo "Usage: $0 {start|stop|reload}" >&2; exit 1 ;;
esac
