#!/usr/bin/env bash
# def.sh — emit the source slice for a symbol's definition(s).
#
# Looks up <name> in ctags_symbols.tsv (optionally filtered by <kind>),
# prints the lines start..end from each matching file, with a header.
# For typical 1-match cases this collapses lookup + Read into one tool call.
#
# <name> may be a single identifier or a |-separated alternation
# ('foo|bar|baz') to fetch defs for several symbols in one call.
#
# Use -B / -A / -C (grep-style) to widen the emitted slice. Useful for
# bringing in doxygen header comments above functions, neighbours of
# #defines, or the YAML body under a schema key.
#
# Usage: def.sh [-B before] [-A after] [-C both] <name> [<kind>]
#   def.sh processMessage
#   def.sh -B 5 ISO15118_AUTH_PNC           # pull in the doc-comment block
#   def.sh -A 20 AcEvseMaximumPower         # YAML key + body under it
#   def.sh pnc_contract struct
#   def.sh 'iso15118_secc_init|iso15118_secc_run|iso15118_secc_destroy'
#
# Env defaults: DEF_BEFORE, DEF_AFTER (both 0 unless overridden).
set -euo pipefail
cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

before=${DEF_BEFORE:-0}
after=${DEF_AFTER:-0}

while getopts "B:A:C:h" opt; do
  case "$opt" in
    B) before="$OPTARG" ;;
    A) after="$OPTARG" ;;
    C) before="$OPTARG"; after="$OPTARG" ;;
    h|*) echo "usage: def.sh [-B before] [-A after] [-C both] <name> [<kind>]" >&2; exit 2 ;;
  esac
done
shift $((OPTIND - 1))

if [[ $# -lt 1 ]]; then
  echo "usage: def.sh [-B before] [-A after] [-C both] <name> [<kind>]" >&2
  exit 2
fi

name="$1"
kind="${2:-}"

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
"$SCRIPT_DIR/index-ensure.sh" >/dev/null

# Wrap in (...) so a |-separated <name> becomes a PCRE alternation.
# Single-name input is unchanged: ^(foo)\t matches identically to ^foo\t.
#
# Kind aliasing: ctags files `typedef struct { ... } X;` under kind=typedef,
# but users naturally query `def.sh X struct`. When kind is struct/enum/union,
# accept typedef hits too and post-filter on the typedef body content below.
case "$kind" in
  struct|enum|union)
    kind_alt="(${kind}|typedef)"
    ;;
  "")
    kind_alt=""
    ;;
  *)
    kind_alt="(${kind})"
    ;;
esac

if [[ -n "$kind_alt" ]]; then
  pattern=$(printf '^(%s)\t%s\t' "$name" "$kind_alt")
else
  pattern=$(printf '^(%s)\t' "$name")
fi

mapfile -t matches < <(grep -P "$pattern" ctags_symbols.tsv || true)

if (( ${#matches[@]} == 0 )); then
  echo "no matches for '$name'${kind:+ (kind=$kind)}" >&2
  exit 1
fi

# For `typedef struct { ... } name;` (and union/enum variants), ctags emits
# the typedef tag at the line containing `name` — not at the `typedef` keyword.
# So start==end and the body never appears in the slice. Walk back through
# balanced braces to find the matching `{`, then back a few lines to the
# `typedef` keyword, and use that as the real start.
typedef_open_line() {
  local file="$1" close_line="$2"
  awk -v closeln="$close_line" '
    NR <= closeln { lines[NR] = $0 }
    END {
      depth = 0
      for (i = closeln; i >= 1; i--) {
        n_close = gsub(/\}/, "&", lines[i])
        n_open  = gsub(/\{/, "&", lines[i])
        depth += n_close - n_open
        if (depth == 0 && (n_close > 0 || n_open > 0)) {
          # Found the matching {. Look back up to ~4 lines for "typedef".
          floor_ln = (i > 4 ? i - 4 : 1)
          for (j = i; j >= floor_ln; j--) {
            if (lines[j] ~ /(^|[[:space:]])typedef([[:space:]]|$)/) {
              print j; exit
            }
          }
          print i
          exit
        }
      }
    }
  ' "$file"
}

emitted=0
for m in "${matches[@]}"; do
  IFS=$'\t' read -r m_name m_kind m_path m_start m_end <<< "$m"

  if [[ "$m_kind" == "typedef" && "$m_start" == "$m_end" ]]; then
    line_text=$(sed -n "${m_start}p" "$m_path")
    if [[ "$line_text" =~ ^[[:space:]]*\}[[:space:]]*[A-Za-z_][A-Za-z0-9_]*[[:space:]]*\; ]]; then
      adjusted=$(typedef_open_line "$m_path" "$m_end")
      [[ -n "$adjusted" && "$adjusted" -lt "$m_start" ]] && m_start="$adjusted"
    fi
  fi

  # Verify alias: when user asked for struct/enum/union and we matched a
  # typedef, only keep it if the body actually `typedef <kind>`.
  if [[ "$m_kind" == "typedef" ]]; then
    case "$kind" in
      struct|enum|union)
        td_line=$(sed -n "${m_start}p" "$m_path")
        if [[ ! "$td_line" =~ typedef[[:space:]]+${kind}[[:space:]] ]]; then
          continue
        fi
        ;;
    esac
  fi

  emit_start=$(( m_start - before ))
  (( emit_start < 1 )) && emit_start=1
  emit_end=$(( m_end + after ))

  printf '=== %s (%s) %s:%s-%s ===\n' "$m_name" "$m_kind" "$m_path" "$emit_start" "$emit_end"
  sed -n "${emit_start},${emit_end}p" "$m_path"
  printf '\n'
  emitted=1
done

if (( !emitted )); then
  echo "no matches for '$name'${kind:+ (kind=$kind)}" >&2
  exit 1
fi
