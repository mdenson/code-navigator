#!/usr/bin/env bash
# Full rebuild of code-navigator indices, driven by .code-navigator.json at repo root.
#
# Outputs:
#   ctags_symbols.tsv            — combined TSV across all indices (5 cols)
#   .code-navigator/<name>/cscope.{out,files,...}  — per-index cscope DB (when xref=cscope)
set -euo pipefail

cd "$(git rev-parse --show-toplevel 2>/dev/null || pwd)"

CONFIG=.code-navigator.json
if [[ ! -f "$CONFIG" ]]; then
  echo "error: $CONFIG not found at repo root" >&2
  echo "see .claude/skills/code-navigator/SKILL.md for schema" >&2
  exit 1
fi

mkdir -p .code-navigator
: > ctags_symbols.tsv.tmp

# Iterate indices in config order
mapfile -t INDEX_NAMES < <(jq -r '.indices | keys_unsorted[]' "$CONFIG")

normalize_langs_csv() {
  # ctags' --languages= is case-sensitive. Translate the common usability
  # gotchas so users can write the natural form in config without surprise.
  local input="$1"
  local IFS=','
  local -a parts out=()
  read -ra parts <<< "$input"
  for L in "${parts[@]}"; do
    case "${L,,}" in
      yaml|yml) out+=("Yaml") ;;
      *)        out+=("$L") ;;
    esac
  done
  IFS=','; echo "${out[*]}"
}

for name in "${INDEX_NAMES[@]}"; do
  paths_json=$(jq -r --arg n "$name" '.indices[$n].paths | @json' "$CONFIG")
  excludes_json=$(jq -r --arg n "$name" '.indices[$n].excludes // [] | @json' "$CONFIG")
  globs_json=$(jq -r --arg n "$name" '.indices[$n].source_globs | @json' "$CONFIG")
  langs_raw=$(jq -r --arg n "$name" '.indices[$n].ctags_languages' "$CONFIG")
  kinds=$(jq -r --arg n "$name" '.indices[$n].ctags_kinds // ""' "$CONFIG")
  extra_args_json=$(jq -r --arg n "$name" '.indices[$n].ctags_extra_args // [] | @json' "$CONFIG")
  xref=$(jq -r --arg n "$name" '.indices[$n].xref // "none"' "$CONFIG")

  langs=$(normalize_langs_csv "$langs_raw")

  mapfile -t paths      < <(echo "$paths_json"      | jq -r '.[]')
  mapfile -t excludes   < <(echo "$excludes_json"   | jq -r '.[]')
  mapfile -t globs      < <(echo "$globs_json"      | jq -r '.[]')
  mapfile -t extra_args < <(echo "$extra_args_json" | jq -r '.[]')

  # --- ctags TSV (per-index, appended to combined) -------------------------
  ctags_args=(--fields=+neK --languages="$langs" --output-format=json -R)
  if [[ -n "$kinds" ]]; then
    case "$langs" in
      C|C++) ctags_args+=(--kinds-C="$kinds") ;;
      *)     ctags_args+=(--kinds-"$langs"="$kinds") ;;
    esac
  fi
  langs_csv=",${langs},"
  # Universal Ctags maps .h to C++ by default. For a C-only index that would
  # silently drop every .h file (prototypes, struct defs, macros). Force .h
  # to C when C is in the language set but C++ isn't.
  if [[ "$langs_csv" == *,C,* && "$langs_csv" != *,C++,* ]]; then
    ctags_args+=(--map-C=+.h)
  fi
  # Universal Ctags' YAML map is *.yml by default. Add *.yaml so the common
  # extension is parsed. (Note: the YAML parser still only extracts anchors
  # unless ctags_extra_args supplies a custom --regex-Yaml=... — see SKILL.md.)
  if [[ "$langs_csv" == *,Yaml,* ]]; then
    ctags_args+=(--map-Yaml=+.yaml)
  fi
  for d in "${excludes[@]}"; do ctags_args+=(--exclude="$d"); done
  if (( ${#extra_args[@]} > 0 )); then
    ctags_args+=("${extra_args[@]}")
  fi

  ctags "${ctags_args[@]}" "${paths[@]}" \
    | jq -r '[.name, .kind, .path, .line, (.end // .line)] | @tsv' \
    >> ctags_symbols.tsv.tmp

  # --- cscope DB (per-index, opt-in via xref=cscope) -----------------------
  if [[ "$xref" == "cscope" ]]; then
    idx_dir=".code-navigator/$name"
    mkdir -p "$idx_dir"

    # Build find expression: -name g1 -o -name g2 ...
    find_globs=()
    first=1
    for g in "${globs[@]}"; do
      if (( first )); then
        find_globs+=(-name "$g")
        first=0
      else
        find_globs+=(-o -name "$g")
      fi
    done

    find_excludes=()
    for d in "${excludes[@]}"; do find_excludes+=(! -path "*/$d/*"); done

    find "${paths[@]}" -type f \( "${find_globs[@]}" \) "${find_excludes[@]}" \
      > "$idx_dir/cscope.files.tmp"
    mv "$idx_dir/cscope.files.tmp" "$idx_dir/cscope.files"

    # cscope writes its DB to cwd by default; -f redirects.
    cscope -b -q -k -f "$idx_dir/cscope.out" -i "$idx_dir/cscope.files"
  fi
done

mv ctags_symbols.tsv.tmp ctags_symbols.tsv

# Stamp written last. fresh.sh compares source mtimes to this single point,
# avoiding per-index mtime quirks (cscope sometimes records an earlier mtime
# on cscope.out than the wall-clock build time).
: > .code-navigator/.stamp

# Summary
total=$(wc -l < ctags_symbols.tsv)
printf 'indexed %s symbols across %d index/indices: %s\n' \
  "$total" "${#INDEX_NAMES[@]}" "${INDEX_NAMES[*]}"
