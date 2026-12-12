#!/usr/bin/env bash
# setup-llm-github-user.sh
#
# Provisions a dedicated local OS user whose git reads from GitHub with a
# read-only token, can create local branches and commits, and cannot push.
#
# The guarantee comes from the token, not from this machine. Use either:
#   - a fine-grained PAT with only Contents: read and Metadata: read, or
#   - a token of a machine user that only has the Read role in your org.
# GitHub refuses pushes made with either. The pushInsteadOf rewrite below only
# makes push attempts fail fast locally; the LLM user owns its config and can
# remove it.
#
# No per-repo setup: the user can clone anything the token can read.
# Convergent: re-run to reconcile the config or to rotate the token.
#
# Run as your normal user (needs sudo). The token is read from TOKEN_FILE,
# from stdin, or from a hidden prompt, and never appears in argv.

set -euo pipefail

SCRIPT_NAME=${0##*/}
HOST_ID=$(uname -n)
readonly SCRIPT_NAME HOST_ID

: "${LLM_USER:=agents}"
: "${LLM_SHELL:=/bin/bash}"
: "${LLM_GIT_NAME:=LLM agent}"
: "${LLM_GIT_EMAIL:=${LLM_USER}@${HOST_ID}.local}"
: "${GH_HOST:=github.com}"
: "${TOKEN_USERNAME:=x-access-token}"
: "${PUSH_BLOCK_PREFIX:=readonly-no-push://}"
: "${PROBE_BRANCH:=llm-push-probe}"
TOKEN_FILE=${TOKEN_FILE:-}
VERIFY_REPO=${VERIFY_REPO:-}

LLM_HOME=""
GIT_CONF_DIR=""
CRED_FILE=""
PROBE_DIR=""

log() { printf '[%s] %s\n' "$SCRIPT_NAME" "$*" >&2; }
die() { log "error: $*"; exit 1; }

usage() {
  cat <<EOF
Usage:
  ${SCRIPT_NAME}                     prompts for the token
  ${SCRIPT_NAME} < token.txt         reads the token from stdin
  TOKEN_FILE=path ${SCRIPT_NAME}     reads the token from a file

Environment (current values):
  LLM_USER=${LLM_USER}
  LLM_GIT_NAME=${LLM_GIT_NAME}
  LLM_GIT_EMAIL=${LLM_GIT_EMAIL}
  GH_HOST=${GH_HOST}
  TOKEN_FILE=${TOKEN_FILE:-<unset>}
  VERIFY_REPO=${VERIFY_REPO:-<unset>}   OWNER/REPO of a PRIVATE repo the token can read;
                                        enables the read check and the push probe
EOF
}

require_cmds() {
  local c
  for c in "$@"; do
    command -v "$c" >/dev/null 2>&1 || die "missing command: $c"
  done
}

as_llm() { sudo -u "$LLM_USER" -H -- "$@"; }

# Write stdin to PATH ($1) as LLM_USER with MODE ($2).
# shellcheck disable=SC2016 # $1/$2 are expanded by the inner sh, on purpose
write_as_llm() {
  as_llm sh -c 'umask 077 && cat > "$1" && chmod "$2" "$1"' sh "$1" "$2"
}

# git as LLM_USER with only the config passed via -c: ignores the managed
# config (and its pushInsteadOf) so GitHub itself answers the probe.
probe_git() {
  as_llm env GIT_TERMINAL_PROMPT=0 GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1 git "$@"
}

cleanup() { [[ -z $PROBE_DIR ]] || as_llm rm -rf "$PROBE_DIR"; }
trap cleanup EXIT

read_token() {
  local token
  if [[ -n $TOKEN_FILE ]]; then
    token=$(<"$TOKEN_FILE")
  elif [[ -t 0 ]]; then
    read -rsp "Read-only GitHub token for ${LLM_USER}: " token
    printf '\n' >&2
  else
    token=$(cat)
  fi
  token=${token//[$'\r\n\t ']/}
  [[ -n $token ]] || die "empty token"
  [[ $token =~ ^[A-Za-z0-9_]+$ ]] || die "token contains unexpected characters"
  printf '%s' "$token"
}

resolve_user() {
  LLM_HOME=$(getent passwd "$LLM_USER" | cut -d: -f6)
  GIT_CONF_DIR=$LLM_HOME/.config/git
  CRED_FILE=$GIT_CONF_DIR/credentials
}

ensure_user() {
  if ! id -u "$LLM_USER" >/dev/null 2>&1; then
    sudo useradd --create-home --user-group --shell "$LLM_SHELL" "$LLM_USER"
    log "created user $LLM_USER (no password; use it via sudo -u or a service unit)"
  fi
  resolve_user
}

write_credentials() {
  printf 'https://%s:%s@%s\n' "$TOKEN_USERNAME" "$1" "$GH_HOST" \
    | write_as_llm "$CRED_FILE" 600
  log "stored token in $CRED_FILE"
}

write_git_config() {
  write_as_llm "$GIT_CONF_DIR/config" 644 <<EOF
# Managed by ${SCRIPT_NAME}. Overwritten on every run.
# Personal settings for this user belong in ~/.gitconfig.

[user]
  name = ${LLM_GIT_NAME}
  email = ${LLM_GIT_EMAIL}

# Only this token is used for ${GH_HOST}; inherited helpers are reset.
[credential "https://${GH_HOST}"]
  helper =
  helper = store --file ${CRED_FILE}

# This user has no SSH key, so SSH-style URLs are fetched over HTTPS.
[url "https://${GH_HOST}/"]
  insteadOf = git@${GH_HOST}:
  insteadOf = ssh://git@${GH_HOST}/

# Fast local failure for every push. Not a security boundary, see header.
[url "${PUSH_BLOCK_PREFIX}"]
  pushInsteadOf = https://${GH_HOST}/
  pushInsteadOf = git@${GH_HOST}:
  pushInsteadOf = ssh://git@${GH_HOST}/
EOF
  # Keeps `git config --global` writes out of the managed file above.
  as_llm touch "$LLM_HOME/.gitconfig"
  log "wrote managed git config in $GIT_CONF_DIR/config"
}

verify() {
  local url
  if [[ -z $VERIFY_REPO ]]; then
    log "VERIFY_REPO not set: skipped read check and push probe"
    return 0
  fi
  [[ $VERIFY_REPO =~ ^[A-Za-z0-9._-]+/[A-Za-z0-9._-]+$ ]] \
    || die "invalid VERIFY_REPO '$VERIFY_REPO' (expected OWNER/REPO)"
  url="https://${GH_HOST}/${VERIFY_REPO}.git"

  as_llm env GIT_TERMINAL_PROMPT=0 git ls-remote --heads "$url" >/dev/null \
    || die "read check failed for $VERIFY_REPO (token invalid, expired or no access)"

  PROBE_DIR=$(as_llm mktemp -d)
  probe_git -c init.defaultBranch="$PROBE_BRANCH" init -q "$PROBE_DIR"
  probe_git -C "$PROBE_DIR" -c user.name=probe -c user.email=probe@invalid \
    commit -q --allow-empty -m probe
  if probe_git -C "$PROBE_DIR" -c credential.helper="store --file $CRED_FILE" \
      push --dry-run --quiet "$url" "HEAD:refs/heads/$PROBE_BRANCH" >/dev/null 2>&1; then
    die "push probe was ACCEPTED: this token can write to $VERIFY_REPO, revoke it on GitHub"
  fi
  log "verified on $VERIFY_REPO: read ok, GitHub refused the push"
}

main() {
  local token
  case ${1:-} in
    -h | --help) usage; return 0 ;;
    '') ;;
    *) usage >&2; return 64 ;;
  esac

  require_cmds git sudo useradd getent id cut mktemp uname
  token=$(read_token)
  sudo -v
  cd /

  ensure_user
  as_llm mkdir -p "$GIT_CONF_DIR"
  write_credentials "$token"
  write_git_config
  verify
  log "done: run git as $LLM_USER, e.g. sudo -u $LLM_USER -H git clone https://${GH_HOST}/OWNER/REPO.git"
}

main "$@"
