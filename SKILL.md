---
name: code-navigator
description: Build and query a unified ctags TSV plus per-index xref backends (cscope for C/C++, ripgrep fallback for other languages) to navigate a primary codebase plus optional secondary trees (e.g. a reference / vendor / sibling repo). Indexed roots, languages, and xref backends are declared in `.code-navigator.json` at repo root. TRIGGER when the user asks where a function/type/macro is defined or used, who calls or is called by a function, what files include a header, asks to *show* / *summarize* / *explain* a function or struct (the TSV's start+end bounds let you Read the exact slice without guessing), or wants to compare or cross-reference behavior against a secondary tree. SKIP for trivially small projects, when the file and line range are already known, or when the requested tree isn't indexed.
---

# code-navigator

Two artifacts, two roles:

- **`ctags_symbols.tsv`** — combined flat symbol table across *all* configured indices, one row per definition, with **start and end line bounds**. Columns: `name<TAB>kind<TAB>path<TAB>start<TAB>end`. Drives lookups *and* exact bounded Reads — no "guess how many lines to read." Paths in column 3 are repo-relative and tell you which tree a hit is from (`src/...` vs `../EcoG-iso15118/...`).
- **`.code-navigator/<index>/cscope.out`** — per-index C/C++ xref DB. Built only for indices with `xref: cscope`. Answers *who calls X*, *what does X call*, *who includes Y*, *every reference to X* — without false positives from comments, strings, or similarly-named symbols. Each tree gets its own DB so "who calls foo" in your code isn't polluted by hits in a reference repo.

## Configuration: `.code-navigator.json` (repo root)

The skill is project-driven via this file. Schema:

```json
{
  "default_index": "primary",
  "indices": {
    "<name>": {
      "paths":             ["src", "..."],            // repo-relative, may include ../paths
      "excludes":          ["build", "bin", "..."],   // dir names matched anywhere in path
      "source_globs":      ["*.c", "*.h"],            // file globs to index
      "ctags_languages":   "C",                        // comma-separated ctags language ids
      "ctags_kinds":       "+p+f+v+g+s+u+t+e",        // kinds for that language; "" = ctags default
      "ctags_extra_args":  ["--regex-Yaml=..."],      // optional, appended verbatim to ctags
      "xref":              "cscope" | "ripgrep" | "none"
    }
  }
}
```

`xref` decides what gets built and how callers/refs queries are answered:

- **`cscope`** — full xref DB (C/C++ only — cscope's parser doesn't understand others). Best fidelity.
- **`ripgrep`** — no xref DB. Callers/refs queries fall back to `rg` text search, with the usual caveat that matches in comments / strings / similar identifiers may produce false positives. The right choice for non-C languages.
- **`none`** — TSV-only. Use when you want definitions/bounded-Read but no xref at all.

Live example (this repo):

```json
{
  "default_index": "primary",
  "indices": {
    "primary": {
      "paths": ["src"],
      "excludes": ["build", "bin", "tools", ".git", "codec"],
      "source_globs": ["*.c", "*.h"],
      "ctags_languages": "C",
      "ctags_kinds": "+p+f+v+g+s+u+t+e",
      "xref": "cscope"
    },
    "ecog": {
      "paths": ["../EcoG-iso15118/iso15118"],
      "excludes": [".git", "__pycache__", ".venv", ".pytest_cache"],
      "source_globs": ["*.py"],
      "ctags_languages": "Python",
      "ctags_kinds": "",
      "xref": "ripgrep"
    }
  }
}
```

Editing this file invalidates the indices — the next `index-ensure.sh` will rebuild.

### Language gotchas (auto-handled, plus one escape hatch)

ctags' defaults bite C-only and YAML-heavy projects in particular. The build script auto-handles the first two; the third needs a per-project regex.

- **C without C++**: ctags maps `.h` to **C++** by default. A `ctags_languages: "C"` index would silently drop every header (prototypes, struct defs, macros). Auto-fixed: `--map-C=+.h` is added when `C` is in the language set but `C++` isn't.
- **YAML naming and extension**: ctags' canonical language id is `Yaml` (case-sensitive); default file map is `*.yml` only. Auto-fixed: `YAML` / `yaml` in config is normalized to `Yaml`, and `--map-Yaml=+.yaml` is added so the common extension is parsed.
- **YAML key extraction**: ctags' YAML parser only emits *anchors* (`&name`). For schema-shaped YAML (EVerest type defs, OpenAPI, JSON Schema), the meaningful identifiers are object keys — and there's no built-in kind for those. Add a `ctags_extra_args` regex per index to define the kind. For 2-space-indented top-level keys (the EVerest types convention):

```json
"ctags_extra_args": [
  "--regex-Yaml=/^[[:space:]]*([A-Za-z_][A-Za-z0-9_]*):[[:space:]]*$/\\1/k,key,YAML key/"
]
```

Pattern shape: `--regex-LANG=/<match>/<name-replacement>/<kind-letter>,<kind-name>,<kind-desc>/`. Tighten the leading `[[:space:]]*` to a fixed indent (`^  ` for two-space, `^    ` for four-space) if the YAML schema gets noisy. The same `--regex-LANG=` mechanism extends any other language whose default kinds aren't enough.

## Freshness — call this before every query block

```bash
.claude/skills/code-navigator/scripts/index-ensure.sh
```

Cheap (~20ms when fresh, ~340ms cold across both indices on this repo, ~200ms incremental). Builds whatever's missing and rebuilds when:

- A configured source file has been added, modified, or deleted (mtime / file count vs `.code-navigator/.stamp`).
- `.code-navigator.json` has been edited.
- `index-build.sh` has been edited (catches build-pipeline changes — e.g., adding a new `--map-LANG=...` rule — that wouldn't bump source mtimes).
- A required index artifact is missing.

**Run it once per query block** — not per query, not once per session. Stale answers cost more than a 20ms freshness check. The check is *conservative*: when in doubt, it rebuilds; it never serves stale results.

### Scripts under `.claude/skills/code-navigator/scripts/`

- `index-ensure.sh` — what callers run. `index-fresh.sh || index-build.sh`.
- `index-fresh.sh` — exit 0 if every index is fresh; prints a one-line `stale: <reason>` on stderr otherwise. Compares source mtimes to a single `.code-navigator/.stamp` file (cscope's `cscope.out` mtime is unreliable — it sometimes records an earlier wall-clock time than the build actually ran, so we can't depend on it for freshness).
- `index-build.sh` — full rebuild. Reads `.code-navigator.json`, iterates `.indices`, appends each index's ctags JSON → TSV into a combined `ctags_symbols.tsv`, builds a per-index cscope DB at `.code-navigator/<name>/cscope.out` for `xref: cscope` entries, writes `.code-navigator/.stamp` last.

## One-shot queries: `def` and `refs`

Two scripts that collapse the typical navigation sequence (lookup → Read → re-read because window guess was wrong) into a single tool call. **Use these first** for almost every navigation question.

### `def.sh [-B before] [-A after] [-C both] <name> [<kind>]` — show me X

Looks up the symbol in the TSV, then prints the exact source slice between its start and end bounds. Works for functions, structs, classes, typedefs, macros — any kind ctags records bounds for.

`-B` / `-A` / `-C` (grep-style) widen the slice with N lines before/after/both. Useful for:

- **Functions / structs** — `-B 3` pulls in the doxygen block above.
- **#defines / enumerators** — `-B 5` reaches the comment that documents the group.
- **YAML keys** — `-A 20` shows the schema body under the key (ctags can only locate the key line itself; widen to see what it defines).

Env defaults: `DEF_BEFORE`, `DEF_AFTER` (both 0).

```bash
.claude/skills/code-navigator/scripts/def.sh processMessage
# === processMessage (function) src/evcc_runtime.c:170-266 ===
# static int processMessage(uint8_t *payload, uint32_t payload_len) {
#   ...full body...
# }
#
# === processMessage (function) src/secc_runtime.c:144-... ===
# static int processMessage(...) { ... }
```

Multiple matches are emitted with clear separators — typical for static functions / header-source pairs / cross-tree mirrored symbols. Pass a `<kind>` to disambiguate (`def.sh foo function`, `def.sh pnc_contract struct`).

**Kind aliasing for aggregates.** `typedef struct { ... } X;` files `X` under ctags' `typedef` kind, but users naturally query `def.sh X struct`. When `<kind>` is `struct` / `enum` / `union`, typedef hits whose body is the matching aggregate are also accepted. Scalar typedefs (`typedef char foo;`) stay rejected so you don't get a spurious match when filtering by aggregate kind.

`<name>` accepts `|`-separated alternation for batch lookups in one call:

```bash
.claude/skills/code-navigator/scripts/def.sh \
  'iso15118_secc_init|iso15118_secc_run|iso15118_secc_destroy' function
```

Quote the argument so the shell doesn't interpret the pipe.

### `refs.sh [-B before] [-A after] [-C both] <name> [<index>]` — where is X used

Emits every reference with a small context window (default ±2 lines; `>` marker on the hit line). cscope's `-0` for `xref: cscope` indices, ripgrep word-boundary search elsewhere. `-B` / `-A` / `-C` flags match `def.sh` for muscle memory.

Env defaults: `REFS_BEFORE`, `REFS_AFTER` (both 2).

```bash
.claude/skills/code-navigator/scripts/refs.sh processMessage primary
# ─── index: primary (xref=cscope) ───
# src/evcc_runtime.c:170  [processMessage]
#      168 | }
#      169 |
#   >  170 | static int processMessage(uint8_t *payload, uint32_t payload_len) {
#      171 |   sm_evcc_event_t msg_type;
#      172 |   int err = 0;
#
# src/evcc_runtime.c:538  [iso15118_evcc_run]
#      536 |     LOG_INFO("Message received, len %u", frame_len);
#      537 |     LOG_ARRAY(LOG_LEVEL_INFO, socket_rx_buffer, frame_len, "%02X");
#   >  538 |     done = processMessage(socket_rx_buffer, frame_len);
#      ...
```

Defaults: search every configured index. Pass a second arg to scope (`primary`, `ecog`, ...). `REFS_LIMIT=0` removes the 50-hit-per-(name, index) cap.

`<name>` accepts `|`-separated alternation. Each name is queried independently and its hits are grouped under a `== name ==` sub-header, so "where is foo / where is bar" is distinguishable in one call:

```bash
.claude/skills/code-navigator/scripts/refs.sh \
  'iso15118_secc_init|iso15118_secc_destroy' primary
```

Both scripts auto-run `index-ensure.sh` first, so you don't need to chain it explicitly.

### When to drop down to the primitives

- The symbol you want isn't in the TSV (e.g., a string literal, a comment, a build-flag name) — go straight to `rg`.
- You want a non-default cscope query (`-2` callees, `-8` includers, `-6` regex) — invoke cscope directly.
- You want the Read parameters but not the body itself (e.g., to feed another tool) — use the awk one-liner below.

```bash
# Emit Read params instead of the body
grep -P '^processMessage\tfunction\t' ctags_symbols.tsv \
  | awk -F'\t' '{printf "Read %s offset=%d limit=%d\n", $3, $4, $5-$4+1}'
```

## Query playbook

### Where is X defined? (TSV — universal across indices)

```bash
grep -P '^X\t' ctags_symbols.tsv                    # all kinds, all trees
grep -P '^X\tfunction\t' ctags_symbols.tsv          # just functions
grep -iP '^x\t' ctags_symbols.tsv                   # case-insensitive
grep -P '^Foo' ctags_symbols.tsv                    # prefix match

# Restrict to a particular tree by path prefix
grep -P '^X\t' ctags_symbols.tsv | awk -F'\t' '$3 ~ /^src\//'
grep -P '^X\t' ctags_symbols.tsv | awk -F'\t' '$3 ~ /EcoG/'
```

Common kinds: `function`, `prototype`, `variable`, `macro`, `struct`, `union`, `typedef`, `enum`, `enumerator`, `member`, `class`, `method` (the last two for Python/C++ trees).

### Who calls X? / What does X call?

For an index with `xref: cscope` (default tree on this repo: `primary`):

```bash
cscope -dL -f .code-navigator/primary/cscope.out -3 X    # callers of X
cscope -dL -f .code-navigator/primary/cscope.out -2 X    # functions called inside X
```

Output is `file function line text`. Pipe through `head -N` for hot symbols. The `-f` flag points cscope at a specific index DB; without it, cscope looks for `cscope.out` in cwd and won't find ours.

For `xref: ripgrep` indices (e.g. `ecog`), there is no DB. Fall back to ripgrep with explicit scoping to that tree:

```bash
rg -n -w 'X\(' ../EcoG-iso15118/iso15118        # call sites — false positives possible
rg -n -w 'X' ../EcoG-iso15118/iso15118          # all references
```

The `-w` (word boundary) and `\(` open-paren are the cheapest filters that knock out most comment/string false positives in practice. State the tradeoff if results look noisy.

### Every reference to X (no false hits)

```bash
cscope -dL -f .code-navigator/<index>/cscope.out -0 X
```

Stronger than grep: ignores matches inside strings/comments. C/C++ only.

### Who includes this header?

```bash
cscope -dL -f .code-navigator/<index>/cscope.out -8 path/to/header.h
```

Use before changing a public API to scope blast radius.

### Free text / regex (last resort)

```bash
cscope -dL -f .code-navigator/<index>/cscope.out -4 "literal string"
cscope -dL -f .code-navigator/<index>/cscope.out -6 'egrep_regex'
```

For comments, log strings, Makefile patterns, plain `rg` is still better — cscope's text search has no advantage there.

## Analytic queries (TSV is a flat table — treat it like one)

```bash
# Functions longer than N lines (refactor candidates)
awk -F'\t' '$2=="function" && ($5-$4) > 200' ctags_symbols.tsv

# All structs / classes / typedefs in a specific tree
awk -F'\t' '$2=="struct" && $3 ~ /^src\//'   ctags_symbols.tsv
awk -F'\t' '$2=="class"  && $3 ~ /EcoG/'     ctags_symbols.tsv

# Symbol density per file
awk -F'\t' '{print $3}' ctags_symbols.tsv | sort | uniq -c | sort -rn | head

# Prototype-vs-definition skew in C tree
awk -F'\t' '$3 ~ /^src\// && $2=="prototype"{p[$1]++}
            $3 ~ /^src\// && $2=="function"{f[$1]++}
            END{for (k in p) if (!(k in f)) print "prototype-only:", k
                 for (k in f) if (!(k in p)) print "definition-only:", k}' \
    ctags_symbols.tsv

# Top 10 longest functions across all trees
awk -F'\t' '$2=="function"{print ($5-$4)"\t"$1"\t"$3":"$4}' ctags_symbols.tsv \
  | sort -rn | head -10
```

The TSV loads cleanly into pandas / sqlite for gnarlier analyses.

## Pick the right tool

| Question                                  | Tool                                                                |
|-------------------------------------------|---------------------------------------------------------------------|
| **Show me `foo`** (body of function/struct/class/macro) | `def.sh foo` (auto-detects kind; pass kind to filter)     |
| **Where is `foo` used / who calls it**    | `refs.sh foo` (cscope on C trees, rg on others)                     |
| Where is `foo` *defined* (path:line only) | `grep -P '^foo\t' ctags_symbols.tsv`                                |
| What does `foo` call (callees, C tree)    | `cscope -dL -f .code-navigator/<idx>/cscope.out -2 foo`             |
| Who includes `foo.h` (C tree)             | `cscope -dL -f .code-navigator/<idx>/cscope.out -8 foo.h`           |
| Regex / free-text search                  | `rg -n` directly (or `cscope -6` on a C tree)                       |
| Functions over N lines / metrics          | `awk -F'\t' ...` on the TSV                                         |
| Already know the file *and* range         | `Read` directly                                                     |

## Hygiene

Index artifacts are local. Ensure they're excluded:

```bash
# Per-checkout (recommended, doesn't impose on other contributors):
printf '%s\n' ctags_symbols.tsv .code-navigator/ >> .git/info/exclude

# OR, repo's .gitignore if the team adopts the skill:
ctags_symbols.tsv
.code-navigator/
```

`.code-navigator.json` itself **should** be tracked — it captures project structure that's useful to share.

## Considered alternatives (not implemented)

Other backends evaluated and intentionally deferred. Each is worth revisiting under a specific trigger; until then they're complexity without a problem.

- **GNU global / gtags** (multi-language xref via the `pygments` plugin). A real upgrade over the ripgrep fallback for non-C trees — token-aware, fewer false positives. Adds `global` + `python3-pygments` as deps and a third xref code path alongside cscope and rg. **Revisit when** rg's noise on a secondary tree (e.g. EcoG) becomes a recurring annoyance.
- **Tree-sitter custom indexer** (ts grammars + `.scm` queries → TSV). Higher-fidelity definitions and exact semantic spans across languages; one extractor instead of ctags' per-language vocabulary. No name resolution — doesn't replace cscope, only ctags. Per-language grammar setup is non-trivial. **Revisit when** ctags' non-C output starts looking wrong, or you want uniform `kind` names across many languages.
- **LSP servers** (clangd, pyright, gopls, rust-analyzer, ...). Highest-fidelity navigation available — type-aware, dynamic-dispatch-aware. Designed for editor sessions, not batch CLI use: per-language daemon, 30-60s warmup, awkward to drive from bash. Breaks the "ensure → grep → done in 100ms" loop. **Revisit when** LSP-quality xref for one specific language becomes the bottleneck and a daemon-wrapping CLI is acceptable.
- **`clangd-indexer`** (clangd's batch mode emits a YAML/JSON xref dump). Real Clang frontend, so it understands templates, overloads, macros, and the include graph that respects the build system. The most interesting near-term *replacement for cscope* on C/C++. Requires `compile_commands.json` (generate via `bear -- make` once). **Revisit when** cscope hits edge cases on macros, generated code, or cross-TU questions — or when this codebase grows enough that cscope's regex-ish parser shows its age.

## Don't

- Don't skip `def.sh` / `refs.sh` and reach for `grep` + `Read` manually for routine "show me X" / "where is X used" questions. The scripts auto-handle freshness, search all configured trees, and emit a complete answer in one tool call. Drop down to primitives only for genuinely off-pattern queries.
- Don't bypass `index-ensure.sh` (or the scripts that wrap it) and call `index-build.sh` directly unless something is genuinely wrong with the indices.
- Don't reach for ripgrep on a `xref: cscope` tree for callers/refs questions — cscope is precise where rg is heuristic. `refs.sh` already picks the right backend per index.
- Don't read a function and "guess" where it ends. `def.sh` reads exactly the start..end span the TSV records.
- Don't index generated codec / build / vendored tool trees — pure noise.
- Don't commit `ctags_symbols.tsv` or `.code-navigator/` (the directory of indices). Do commit `.code-navigator.json` (the config).
