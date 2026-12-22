#!/usr/bin/env bash
# ollama-models-setup.sh — (re)create the Ollama model variants the Hermes
# profiles run on, from ../ollama/*.Modelfile, so a redeployed machine gets
# exactly the context windows and batch sizes the profiles expect.
#
# File name -> tag: the first "_" becomes ":"
#   inkling-2-mini_26b-a5b-iq4_NL-128k.Modelfile -> inkling-2-mini:26b-a5b-iq4_NL-128k
#
# Idempotent: a tag is (re)created only when it is missing or its PARAMETER
# lines differ from the Modelfile. `ollama create` from an existing tag only
# writes a manifest (weights are shared by digest), so this is cheap. A
# missing base model is reported, never pulled: base weights are large and
# pulling them is a deliberate step (`ollama pull <base>`).
#
# Ollama models are machine-wide: running this from any account (tgif,
# agents) yields the same result.

set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODELFILE_DIR="${OLLAMA_MODELFILE_DIR:-$SCRIPT_DIR/../ollama}"

if ! command -v ollama >/dev/null 2>&1; then
  echo "ollama not on PATH; skipping model variants" >&2
  exit 0
fi
if ! ollama list >/dev/null 2>&1; then
  echo "ollama server not reachable; skipping model variants" >&2
  exit 0
fi

# Sorted PARAMETER lines of a Modelfile, or of an installed tag. Empty (not
# an error) when there are none or the tag does not exist yet: under
# `set -eo pipefail` a failing grep would otherwise abort the whole run on
# exactly the fresh-machine case this script exists for.
params_of_file() { { grep -E '^PARAMETER ' "$1" || true; } | sed -E 's/[[:space:]]+/ /g' | sort; }
params_of_tag() { { ollama show --modelfile "$1" 2>/dev/null || true; } | { grep -E '^PARAMETER ' || true; } | sed -E 's/[[:space:]]+/ /g' | sort; }

missing_base=0
shopt -s nullglob
for mf in "$MODELFILE_DIR"/*.Modelfile; do
  name="$(basename "$mf" .Modelfile)"
  tag="${name/_/:}"
  base="$(awk '/^FROM /{print $2; exit}' "$mf")"

  if ! ollama show "$base" >/dev/null 2>&1; then
    echo "  [skip] $tag: base model $base is not installed (ollama pull $base)" >&2
    missing_base=1
    continue
  fi

  # Only the parameters this Modelfile sets have to match; the tag also
  # inherits the base model's own parameters.
  want="$(params_of_file "$mf")"
  have="$(params_of_tag "$tag")"
  if [[ -n "$have" ]] && [[ -z "$(comm -23 <(echo "$want") <(echo "$have"))" ]]; then
    echo "  [ok]   $tag"
    continue
  fi

  echo "  [make] $tag (from $base)"
  if ! out="$(ollama create "$tag" -f "$mf" 2>&1)"; then
    echo "$out" | tail -5 >&2
    exit 1
  fi
done

if [[ $missing_base -ne 0 ]]; then
  echo "Some variants were skipped: pull their base models, then re-run." >&2
fi
