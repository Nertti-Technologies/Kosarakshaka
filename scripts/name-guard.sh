#!/bin/bash
# Fails when a listed product name appears in shipped source (owner rule,
# 2026-08-20: describe the behaviour, never the rival). The list itself lives
# outside the source tree: $KOSA_NAME_GUARD_LIST, or docs/internal/name-guard.txt.
# A line that must name a foreign format as data may carry the marker
# "name-guard: protocol" and is then allowed.
#   scripts/name-guard.sh              check the tree
#   scripts/name-guard.sh --self-test  check that the check works
set -euo pipefail
cd "$(dirname "$0")/.."
LIST="${KOSA_NAME_GUARD_LIST:-docs/internal/name-guard.txt}"
SCAN=(Sources Tests scripts Config project.yml README.md)

check() {   # check <list> <paths...>
  local list="$1"; shift
  if [[ ! -f "$list" ]]; then echo "name-guard: no list at $list; skipped (warning)" >&2; return 0; fi
  local names; names="$(grep -v '^[[:space:]]*#' "$list" | grep -v '^[[:space:]]*$' || true)"
  [[ -z "$names" ]] && { echo "name-guard: list is empty; skipped (warning)" >&2; return 0; }
  local existing=(); for p in "$@"; do [[ -e "$p" ]] && existing+=("$p"); done
  local hits
  hits="$(grep -RInwiF -f <(printf '%s\n' "$names") --exclude-dir=.build --exclude=name-guard.sh -- "${existing[@]}" 2>/dev/null | grep -v 'name-guard: protocol' || true)"
  if [[ -n "$hits" ]]; then
    echo "name-guard: product names in source (describe the behaviour instead):" >&2
    echo "$hits" >&2
    return 1
  fi
  echo "name-guard: clean"
}

if [[ "${1:-}" == "--self-test" ]]; then
  tmp="$(mktemp -d)"; trap 'rm -rf "$tmp"' EXIT
  printf '# comment\nZebraCleanPro\n' > "$tmp/list"
  mkdir -p "$tmp/src"; printf 'let a = 1\n' > "$tmp/src/ok.swift"
  check "$tmp/list" "$tmp/src" >/dev/null 2>&1 || { echo "self-test: clean tree failed" >&2; exit 1; }
  printf '// inspired by zebracleanpro\n' > "$tmp/src/bad.swift"
  out="$(check "$tmp/list" "$tmp/src" 2>&1)" && { echo "self-test: planted name not caught" >&2; exit 1; }
  grep -q "bad.swift:1" <<<"$out" || { echo "self-test: location missing: $out" >&2; exit 1; }
  printf 'let scheme = "zebracleanpro://" // name-guard: protocol\n' > "$tmp/src/bad.swift"
  check "$tmp/list" "$tmp/src" >/dev/null 2>&1 || { echo "self-test: protocol marker not honoured" >&2; exit 1; }
  check "$tmp/missing" "$tmp/src" >/dev/null 2>&1 || { echo "self-test: absent list must pass" >&2; exit 1; }
  echo "name-guard: self-test passed"
  exit 0
fi

check "$LIST" "${SCAN[@]}"
