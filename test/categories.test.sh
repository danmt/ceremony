#!/usr/bin/env bash
# Contract tests for .github/scripts/category-check.sh (#644): every workflow
# ceremony ships, and every whole-workflow stub in docs/CONSUMERS.md, starts
# with one `# category:` line from the vocabulary. set -u, not -e: failures
# are behavior for the harness to inspect.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
. "$ROOT/test/harness.sh"

SCRIPT="$ROOT/.github/scripts/category-check.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# tree <name> — a minimal tree: one categorized workflow and a guide whose
# one stub is categorized, plus an overlay fragment that is not a stub.
tree() {
  local t="$TMP/$1"
  mkdir -p "$t/.github/workflows" "$t/docs"
  printf '# category: test\nname: ci\non: push\njobs: {}\n' >"$t/.github/workflows/ci.yml"
  cat >"$t/docs/CONSUMERS.md" <<'MD'
# Consumers

```yaml
# category: housekeeping
name: housekeeping
on: push
jobs: {}
```

An overlay patches a stub and is not one:

```yaml
on:
  workflow_dispatch:
```
MD
  printf '%s\n' "$t"
}

good="$(tree good)"
check "a categorized tree passes" 0 "1 workflow file(s) and 1 guide stub(s)" bash "$SCRIPT" "$good"

t="$(tree missing)"
printf 'name: release\non: push\njobs: {}\n' >"$t/.github/workflows/release.yml"
check "a workflow with no category line fails, naming the file" 1 \
  ".github/workflows/release.yml: line 1 is not a category line" bash "$SCRIPT" "$t"

t="$(tree late)"
printf 'name: release\n# category: release\non: push\njobs: {}\n' >"$t/.github/workflows/release.yml"
check "the line counts only as line 1" 1 \
  ".github/workflows/release.yml: line 1 is not a category line" bash "$SCRIPT" "$t"

t="$(tree word)"
printf '# category: chores\nname: x\non: push\njobs: {}\n' >"$t/.github/workflows/x.yml"
check "a word outside the vocabulary fails" 1 "line 1 is not a category line" bash "$SCRIPT" "$t"

t="$(tree spacing)"
printf '#category: test\nname: x\non: push\njobs: {}\n' >"$t/.github/workflows/x.yml"
check "the spelling is exact" 1 "line 1 is not a category line" bash "$SCRIPT" "$t"

t="$(tree two)"
printf '# category: test\n# category: guard\nname: x\non: push\njobs: {}\n' >"$t/.github/workflows/x.yml"
check "a file carries exactly one category line" 1 "carries 2 category lines" bash "$SCRIPT" "$t"

t="$(tree yaml)"
printf 'name: x\non: push\njobs: {}\n' >"$t/.github/workflows/x.yaml"
check "the .yaml spelling is scanned too" 1 ".github/workflows/x.yaml: line 1" bash "$SCRIPT" "$t"

t="$(tree stub)"
cat >>"$t/docs/CONSUMERS.md" <<'MD'

```yaml
name: labels
on: push
jobs: {}
```
MD
check "a guide stub without the line fails, naming its line" 1 \
  "docs/CONSUMERS.md:" bash "$SCRIPT" "$t"

t="$(tree empty)"
rm "$t/.github/workflows/ci.yml"
check "no workflow files is a broken scan, not a pass" 1 "the scan is broken" bash "$SCRIPT" "$t"

for word in build test release deploy housekeeping guard; do
  t="$(tree "w-$word")"
  printf '# category: %s\nname: x\non: push\njobs: {}\n' "$word" >"$t/.github/workflows/x.yml"
  check "'$word' is in the vocabulary" 0 "2 workflow file(s)" bash "$SCRIPT" "$t"
done

check "this repository's own workflows and guide pass" 0 "carry a category line" bash "$SCRIPT"

# The vocabulary has one home in the script and one table in the guide; the
# two must name the same six words.
guide_words() {
  awk '/^## Workflow categories$/ { on = 1; next } on && /^## / { exit }
       on && /^\| `[a-z]+` \|/ { w = $2; gsub(/`/, "", w); print w }' "$ROOT/docs/CONSUMERS.md" | tr '\n' ' '
}
script_words() { sed -n 's/^VOCAB="\(.*\)"$/\1 /p' "$SCRIPT"; }
check "the guide's table and the script name the same vocabulary" 0 "$(script_words)" guide_words

summary
