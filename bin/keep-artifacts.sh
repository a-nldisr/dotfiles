#!/usr/bin/env bash
# keep-artifacts.sh — shared bin/ artifact retention (per-repo default convention)
#
# Keeps the newest KEEP stamped artifacts in <repo>/bin/, symlinks
# bin/latest -> the newest artifact, and deletes the rest. Only stamped
# artifacts (<binary>-YYYYMMDD-HHMMSS, UTC) are touched; anything else in bin/
# is left alone.
#
# Convention (per repo, nothing LLM-generated):
#   builds go into bin/ (gitignored — never committed)
#   artifacts are bin/<binary>-<YYYYMMDD-HHMMSS>
#   bin/latest symlinks to the newest artifact
#   keep the last 3 (KEEP_ARTIFACTS=<n> overrides)
#
# Each repo's build task builds into bin/ and then calls
# `keep-artifacts.sh <binary>` from the repo root. Example (Taskfile.yaml):
#   - STAMP=$(date -u +%Y%m%d-%H%M%S) && go build -v -o bin/<binary>-$STAMP ./cmd/<binary> \
#       && keep-artifacts.sh <binary>
#
# Prerequisite: this script installed onto PATH (e.g. `make bin` in dotfiles,
# which symlinks bin/keep-artifacts.sh into /usr/local/bin).
#
# Usage: keep-artifacts.sh <binary>   (run from the repo root)
set -euo pipefail

binary="${1:?usage: keep-artifacts.sh <binary>}"
keep="${KEEP_ARTIFACTS:-3}"
repo="$(pwd -P)"

if [[ ! -e "$repo/.git" ]]; then
  echo "keep-artifacts.sh: $repo is not a repo root (missing .git) — run from the repo root" >&2
  exit 1
fi

bin="$repo/bin"
mkdir -p "$bin"

# Stamped artifacts only; sort is chronological because the stamp is ISO-8601.
mapfile -t artifacts < <(find "$bin" -maxdepth 1 -type f -name "$binary-[0-9][0-9][0-9][0-9][0-9][0-9][0-9][0-9]-[0-9][0-9][0-9][0-9][0-9][0-9]" | sort)

n=${#artifacts[@]}
excess=$((n - keep))
if ((excess > 0)); then
  for ((i = 0; i < excess; i++)); do
    echo "pruned: $(basename "${artifacts[i]}")"
    rm -f "${artifacts[i]}"
  done
fi

if ((n > 0)); then
  newest="${artifacts[$((n - 1))]}"
  ln -sfn "$(basename "$newest")" "$bin/latest"
  echo "latest -> $(basename "$newest")"
else
  rm -f "$bin/latest"
  echo "no artifacts present"
fi
