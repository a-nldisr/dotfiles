#!/usr/bin/env bash
set -euo pipefail
# Link the shared skills repo into the global skills dir and into every
# Hermes profile's skills dir, and register it as an external skills source
# per profile. Load the writing rules skill in every session. Idempotent.

# Shared checkout used by every account (tgif + agents); see /opt/Git.
SKILLS_DIR="${HERMES_GIT_DIR:-/opt/Git}/skills"
HERMES_SKILLS="$HOME/.hermes/skills"
# The writing rules for all agents. skills.auto_load puts the full text in the
# system prompt of each session. An installed skill alone is not always read.
WRITING_SKILL="ste100-communication"

if [[ ! -f "$SKILLS_DIR/authoring/$WRITING_SKILL/SKILL.md" ]]; then
  echo "WARNING: $WRITING_SKILL is not in $SKILLS_DIR. Agents get no writing rules." >&2
  echo "WARNING: update the skills repo, then run this script again." >&2
fi

# Every profile that exists in HERMES_HOME: a fixed list silently skipped
# new agents (graphicsdesigner got no external_dirs and saw no shared skills).
PROFILES=()
for d in "$HOME"/.hermes/profiles/*/; do
  [[ -d "$d" ]] && PROFILES+=("$(basename "$d")")
done

# --- global ~/.hermes/skills --------------------------------------------------
mkdir -p "$HERMES_SKILLS"
for skill_dir in "$SKILLS_DIR"/*/; do
  [[ -d "$skill_dir" ]] || continue
  skill=$(basename "$skill_dir")
  target="$HERMES_SKILLS/$skill"
  if [[ -L "$target" ]]; then
    echo "Already linked: $skill -> $(readlink "$target")"
  elif [[ -d "$target" ]]; then
    echo "Skipping $skill — exists as real dir"
  else
    ln -s "$skill_dir" "$target"
    echo "Linked: $skill -> $skill_dir"
  fi
done

# --- per-profile skills dirs ----------------------------------------------------
for profile in "${PROFILES[@]}"; do
  profile_skills="$HOME/.hermes/profiles/$profile/skills"
  mkdir -p "$profile_skills"

  for skill_dir in "$SKILLS_DIR"/*/; do
    [[ -d "$skill_dir" ]] || continue
    skill=$(basename "$skill_dir")
    target="$profile_skills/$skill"
    if [[ -L "$target" ]]; then
      echo "Already linked: $profile/$skill"
    elif [[ -d "$target" ]]; then
      echo "Skipping $profile/$skill — exists as real dir"
    else
      ln -s "$skill_dir" "$target"
      echo "Linked: $profile/$skill -> $skill_dir"
    fi
  done

  # Newer hermes requires a list here; a bare string is rejected.
  hermes -p "$profile" config set skills.external_dirs "[\"$SKILLS_DIR\"]"
  echo "  [$profile] skills.external_dirs = $SKILLS_DIR"
  hermes -p "$profile" config set skills.auto_load "[\"$WRITING_SKILL\"]"
  echo "  [$profile] skills.auto_load = $WRITING_SKILL"
done

# The default profile (plain `hermes`, no -p) is not in profiles/.
hermes -p default config set skills.auto_load "[\"$WRITING_SKILL\"]"
echo "  [default] skills.auto_load = $WRITING_SKILL"
