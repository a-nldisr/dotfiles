#!/usr/bin/env bash
# hermes-gateway-setup.sh: give the CURRENT account its own Hermes gateway,
# as a systemd user unit that Hermes's client-side identity check accepts.
#
# Usage: scripts/hermes-gateway-setup.sh [--profile architect]
# Run it as yourself for your gateway; agent-dispatch runs the same logic as
# its runtime user (task hermes:gateway).
#
# Why per account. Every `hermes -p <profile> -z ...` first looks up the
# gateway unit for that profile in BOTH systemd scopes and verifies it
# belongs to the calling account:
#   - a system unit (/etc/systemd/system/hermes-gateway-*.service, e.g. from
#     `gateway install --system`) is seen by every account and breaks all but
#     the one it runs as (service_account_mismatch). Never install one.
#   - each account installs its own USER unit. Hermes keeps gateway locks per
#     OS user, so accounts coexist.
#   - one messaging bot token, one gateway: only one account's profiles may
#     hold it.
#
# Why the drop-in. `hermes gateway install` writes ExecStart as
# `python -I -c "<bootstrap code>"`. Recent `systemctl show` prints argv
# unquoted, so Hermes's verifier re-splits the code and rejects its own unit
# (service_identity_unverified). The drop-in points ExecStart at the plain
# launcher (~/.local/bin/hermes from scripts/hermes-install.sh), which
# verifies, survives reinstalls, and follows upgrades.
#
# Requires linger (sudo loginctl enable-linger $USER) so the user manager
# runs without a login session.

set -euo pipefail

# Hermes state must belong to the account itself; as root this would create a
# root-run gateway and root-owned files in its home (the original breakage).
if [ "$(id -u)" -eq 0 ]; then
  echo "refusing to run as root; run it as the account that should own the gateway" >&2
  exit 1
fi

PROFILE=architect

usage() {
  echo "usage: hermes-gateway-setup.sh [--profile NAME]   (default: architect)" >&2
  exit 2
}

while [ $# -gt 0 ]; do
  case "$1" in
    --profile) [ $# -ge 2 ] || usage; PROFILE="$2"; shift 2 ;;
    -h|--help) usage ;;
    *) echo "unknown argument: $1" >&2; usage ;;
  esac
done

# The launcher layout from scripts/hermes-install.sh (also what agent-dispatch uses).
PATH="$HOME/.local/bin:$HOME/.nix-profile/bin:/usr/local/bin:/usr/bin:/bin"
export PATH
# sudo -i does not always open a logind session; point at the lingering
# user manager explicitly.
export XDG_RUNTIME_DIR="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
export DBUS_SESSION_BUS_ADDRESS="${DBUS_SESSION_BUS_ADDRESS:-unix:path=$XDG_RUNTIME_DIR/bus}"

me=$(id -un)
launcher="$HOME/.local/bin/hermes"
if [ "$PROFILE" = default ]; then
  unit=hermes-gateway.service
  profile_args=()
else
  unit="hermes-gateway-$PROFILE.service"
  profile_args=(--profile "$PROFILE")
fi
unit_dir="$HOME/.config/systemd/user"

echo "installing $unit for $me (HOME=$HOME)"

if [ ! -x "$launcher" ]; then
  echo "$launcher missing or dangling (run: scripts/hermes-install.sh)" >&2
  exit 1
fi

for dir in /etc/systemd/system /usr/lib/systemd/system /lib/systemd/system; do
  if [ -e "$dir/$unit" ]; then
    echo "system-scope $dir/$unit exists: it shadows every account's gateway." >&2
    echo "remove it first: sudo systemctl disable --now $unit && sudo rm $dir/$unit" >&2
    exit 1
  fi
done

if ! systemctl --user show-environment >/dev/null 2>&1; then
  echo "no systemd user manager for $me (run: sudo loginctl enable-linger $me)" >&2
  exit 1
fi

# stdin is this script (bash -s): keep hermes from reading the rest of it.
"$launcher" "${profile_args[@]}" gateway install --force --no-start-now --start-on-login </dev/null

mkdir -p "$unit_dir/$unit.d"
cat > "$unit_dir/$unit.d/10-launcher.conf" <<EOF
# Written by scripts/hermes-gateway-setup.sh; rerun it instead of
# editing. Replaces the installer's 'python -I -c' ExecStart with the plain
# launcher, which Hermes's identity check accepts (see the script header).
[Service]
ExecStart=
ExecStart=%h/.local/bin/hermes ${profile_args[*]} gateway run
EOF

systemctl --user daemon-reload
systemctl --user enable "$unit" >/dev/null 2>&1 || true
systemctl --user restart "$unit"

# Gateway startup takes a few seconds; a crash loop shows within ~20s.
for _ in $(seq 1 20); do
  state=$(systemctl --user show "$unit" -p ActiveState --value)
  [ "$state" = active ] || break
  sleep 1
done
state=$(systemctl --user show "$unit" -p ActiveState,SubState,NRestarts --value | tr '\n' ' ')
case "$state" in
  "active running 0 ") echo "$unit running for $me" ;;
  *)
    echo "$unit not healthy: $state" >&2
    journalctl --user -u "$unit" -n 20 --no-pager >&2 || true
    exit 1 ;;
esac
