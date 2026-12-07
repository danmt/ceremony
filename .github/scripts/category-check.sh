#!/usr/bin/env bash
# Workflow category guard (#644). Every workflow ceremony ships starts with
# one `# category: <word>` line, and readers (crew, Fleet World) classify a
# run by that line instead of by a list of file names. Two surfaces carry it:
# the workflows in .github/workflows/, and every whole-workflow stub in
# docs/CONSUMERS.md — a ```yaml block with a top-level `name:` and `on:`, as
# opposed to an overlay fragment that patches one — because a stub
# without the line is how a consumer ends up without it.
#
# Usage: category-check.sh [tree-dir]   (default: the repository root)
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
tree="${1:-$ROOT}"
VOCAB="build test release deploy housekeeping guard"

failures=0
fail() {
  printf 'category-check: %s\n' "$*" >&2
  failures=$((failures + 1))
}

# first_ok LINE — is LINE exactly one category line from the vocabulary?
first_ok() {
  local word
  case "$1" in
    "# category: "*) word="${1#"# category: "}" ;;
    *) return 1 ;;
  esac
  case " $VOCAB " in
    *" $word "*) return 0 ;;
  esac
  return 1
}

shopt -s nullglob
files=("$tree"/.github/workflows/*.yml "$tree"/.github/workflows/*.yaml)
[ "${#files[@]}" -gt 0 ] || fail "no workflow files under $tree/.github/workflows — the scan is broken"
for f in "${files[@]}"; do
  first="$(head -n 1 "$f")"
  first_ok "$first" || fail "${f#"$tree"/}: line 1 is not a category line from [$VOCAB]: $first"
  n="$(grep -c '^# category:' "$f" || true)"
  [ "$n" -eq 1 ] || fail "${f#"$tree"/}: carries $n category lines; a file carries exactly one"
done

# The guide's whole-workflow stubs: "<start line>\t<first line>" per block
# that has a top-level `name:` and `on:`.
guide="$tree/docs/CONSUMERS.md"
stubs=0
if [ -f "$guide" ]; then
  while IFS=$'\t' read -r at first; do
    stubs=$((stubs + 1))
    first_ok "$first" || fail "docs/CONSUMERS.md:$at: a workflow stub whose first line is not a category line: $first"
  done < <(awk '
    /^```yaml$/ { inb = 1; start = NR + 1; first = ""; n = 0; hason = 0; hasname = 0; next }
    inb && /^```$/ { if (hason && hasname) printf "%d\t%s\n", start, first; inb = 0; next }
    inb { n++; if (n == 1) first = $0; if ($0 ~ /^on:/) hason = 1; if ($0 ~ /^name:/) hasname = 1 }
  ' "$guide")
  [ "$stubs" -gt 0 ] || fail "docs/CONSUMERS.md carries no workflow stub — the scan is broken"
fi

if [ "$failures" -gt 0 ]; then
  exit 1
fi
printf 'category-check: %d workflow file(s) and %d guide stub(s) carry a category line\n' "${#files[@]}" "$stubs"
