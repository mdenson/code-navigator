#!/usr/bin/env bash
# Exit 0 iff all configured indices are fresh:
#   - .code-navigator/.stamp exists, newer than .code-navigator.json
#   - .code-navigator/.stamp newer than index-build.sh (catches build-pipeline edits)
#   - ctags_symbols.tsv exists
#   - per-index cscope DB exists when xref=cscope
#   - file count matches the source tree (catches adds/deletes)
#   - no source file is newer than the build stamp
# Prints a one-line reason on stderr when stale.
set -e

cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

CONFIG=.code-navigator.json
STAMP=.code-navigator/.stamp
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
BUILDER="$SCRIPT_DIR/index-build.sh"

if [[ ! -f "$CONFIG" ]]; then
  echo "stale: $CONFIG missing" >&2
  exit 1
fi

if [[ ! -f "$STAMP" ]]; then
  echo "stale: $STAMP missing (no successful build yet)" >&2
  exit 1
fi

if [[ ! -f ctags_symbols.tsv ]]; then
  echo "stale: ctags_symbols.tsv missing" >&2
  exit 1
fi

if [[ "$CONFIG" -nt "$STAMP" ]]; then
  echo "stale: $CONFIG edited since last build" >&2
  exit 1
fi

if [[ "$BUILDER" -nt "$STAMP" ]]; then
  echo "stale: index-build.sh edited since last build" >&2
  exit 1
fi

mapfile -t INDEX_NAMES < <(jq -r '.indices | keys_unsorted[]' "$CONFIG")

for name in "${INDEX_NAMES[@]}"; do
  paths_json=$(jq -r --arg n "$name" '.indices[$n].paths | @json' "$CONFIG")
  excludes_json=$(jq -r --arg n "$name" '.indices[$n].excludes // [] | @json' "$CONFIG")
  globs_json=$(jq -r --arg n "$name" '.indices[$n].source_globs | @json' "$CONFIG")
  xref=$(jq -r --arg n "$name" '.indices[$n].xref // "none"' "$CONFIG")

  mapfile -t paths    < <(echo "$paths_json"    | jq -r '.[]')
  mapfile -t excludes < <(echo "$excludes_json" | jq -r '.[]')
  mapfile -t globs    < <(echo "$globs_json"    | jq -r '.[]')

  find_globs=()
  first=1
  for g in "${globs[@]}"; do
    if (( first )); then find_globs+=(-name "$g"); first=0
    else find_globs+=(-o -name "$g"); fi
  done

  find_excludes=()
  for d in "${excludes[@]}"; do find_excludes+=(! -path "*/$d/*"); done

  current_count=$(find "${paths[@]}" -type f \( "${find_globs[@]}" \) "${find_excludes[@]}" | wc -l)

  if [[ "$xref" == "cscope" ]]; then
    idx_dir=".code-navigator/$name"
    if [[ ! -f "$idx_dir/cscope.out" || ! -f "$idx_dir/cscope.files" ]]; then
      echo "stale: $name cscope DB missing" >&2
      exit 1
    fi
    indexed_count=$(wc -l < "$idx_dir/cscope.files")
    if [[ "$current_count" != "$indexed_count" ]]; then
      echo "stale: $name file count drift ($indexed_count indexed, $current_count on disk)" >&2
      exit 1
    fi
  fi

  newer=$(find "${paths[@]}" -type f \( "${find_globs[@]}" \) "${find_excludes[@]}" \
            -newer "$STAMP" -print -quit)
  if [[ -n "$newer" ]]; then
    echo "stale: $name source newer than stamp ($newer)" >&2
    exit 1
  fi
done

exit 0
