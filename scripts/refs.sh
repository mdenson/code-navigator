#!/usr/bin/env bash
# refs.sh — show every place a symbol is used, with a small context window
# around each hit. cscope -0 (precise) for xref=cscope indices; ripgrep word-
# boundary search for everything else.
#
# <name> may be a single identifier or a |-separated alternation
# ('foo|bar|baz'). Each name is queried independently per index and its
# hits are grouped under a sub-header — keeps "where is foo / where is bar"
# distinguishable in one call.
#
# Usage: refs.sh [-B before] [-A after] [-C both] <name> [<index>]
#   refs.sh processMessage              # search all indices, ±2 context
#   refs.sh -C 5 processMessage         # ±5 context
#   refs.sh -B 0 -A 8 my_macro          # show what comes after a macro use
#   refs.sh 'iso15118_secc_init|iso15118_secc_run'
#
# Env defaults:
#   REFS_BEFORE   lines of context above each hit (default 2)
#   REFS_AFTER    lines of context below each hit (default 2)
#   REFS_LIMIT    max hits per (name, index) pair (default 50; 0 = unlimited)
set -euo pipefail
cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

before=${REFS_BEFORE:-2}
after=${REFS_AFTER:-2}
limit="${REFS_LIMIT:-50}"

while getopts "B:A:C:h" opt; do
  case "$opt" in
    B) before="$OPTARG" ;;
    A) after="$OPTARG" ;;
    C) before="$OPTARG"; after="$OPTARG" ;;
    h|*) echo "usage: refs.sh [-B before] [-A after] [-C both] <name> [<index>]" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

if [[ $# -lt 1 ]]; then
  echo "usage: refs.sh [-B before] [-A after] [-C both] <name> [<index>]" >&2
  exit 2
fi

raw_name="$1"
restrict="${2:-}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
"$SCRIPT_DIR/index-ensure.sh" >/dev/null

# Split |-separated <name> into per-symbol queries.
IFS='|' read -ra NAMES <<< "$raw_name"

CONFIG=.code-navigator.json
mapfile -t INDEX_NAMES < <(jq -r '.indices | keys_unsorted[]' "$CONFIG")

emit_context() {
  local file="$1" line="$2" tag="${3:-}"
  local lo=$((line - before)); (( lo < 1 )) && lo=1
  local hi=$((line + after))
  if [[ -n "$tag" ]]; then
    printf '%s:%d  %s\n' "$file" "$line" "$tag"
  else
    printf '%s:%d\n' "$file" "$line"
  fi
  awk -v lo="$lo" -v hi="$hi" -v hit="$line" '
    NR >= lo && NR <= hi {
      mark = (NR == hit ? ">" : " ")
      printf "  %s %4d | %s\n", mark, NR, $0
    }
    NR > hi { exit }
  ' "$file"
  printf '\n'
}

found=0

for idx in "${INDEX_NAMES[@]}"; do
  [[ -n "$restrict" && "$idx" != "$restrict" ]] && continue
  xref=$(jq -r --arg n "$idx" '.indices[$n].xref // "none"' "$CONFIG")
  paths_json=$(jq -r --arg n "$idx" '.indices[$n].paths | @json' "$CONFIG")
  mapfile -t paths < <(echo "$paths_json" | jq -r '.[]')

  printf '─── index: %s (xref=%s) ───\n' "$idx" "$xref"

  for name in "${NAMES[@]}"; do
    if (( ${#NAMES[@]} > 1 )); then
      printf '== %s ==\n' "$name"
    fi

    count=0
    truncated=0
    case "$xref" in
      cscope)
        idx_dir=".code-navigator/$idx"
        while IFS=' ' read -r f fn ln _rest; do
          [[ -z "${f:-}" ]] && continue
          if (( limit > 0 && count >= limit )); then truncated=1; break; fi
          emit_context "$f" "$ln" "[$fn]"
          found=1
          count=$((count + 1))
        done < <(cscope -dL -f "$idx_dir/cscope.out" -0 "$name" 2>/dev/null || true)
        ;;
      ripgrep|none)
        while IFS=: read -r f ln _rest; do
          [[ -z "${f:-}" ]] && continue
          if (( limit > 0 && count >= limit )); then truncated=1; break; fi
          emit_context "$f" "$ln"
          found=1
          count=$((count + 1))
        done < <(rg -n -w "$name" "${paths[@]}" 2>/dev/null || true)
        ;;
    esac

    if (( count == 0 )); then
      printf '(no hits)\n\n'
    elif (( truncated )); then
      printf '(truncated at %d hits — set REFS_LIMIT=0 for all)\n\n' "$limit"
    fi
  done
done

if (( !found )); then
  echo "no references found for '$raw_name'${restrict:+ (index=$restrict)}" >&2
  exit 1
fi
