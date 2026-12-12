#!/usr/bin/env bash
# shellcheck disable=SC2016 # the bash -c programs expand in the child, not here
# No duplicate test CI after a merge (#645 B). lib/tested-tree.sh decides;
# actions/tested-tree/run.sh gathers the facts. Every doubt runs CI. set -u,
# not -e: failures are behaviour for the harness to read.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
. "$ROOT/test/harness.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# ---- the decision ---------------------------------------------------------------
TREE=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
GOOD="ceremony-tested-tree-$TREE hd pull_request success .github/workflows/ci.yml false"
decide() { # KEY=VALUE... over a push whose merged PR passed this workflow on its tree
  env EVENT=push CATEGORY="# category: test" PUSH_TREE="$TREE" MERGED_HEAD=hd \
    OWN_PATH=.github/workflows/ci.yml CANDIDATES="$GOOD" "$@" bash "$ROOT/lib/tested-tree.sh"
}
cand() { # $1 = a field to change: name|head|event|conclusion|path|expired, $2 = its value
  local name="ceremony-tested-tree-$TREE" head=hd event=pull_request conclusion=success path=.github/workflows/ci.yml expired=false
  printf -v "$1" '%s' "$2"
  printf '%s %s %s %s %s %s\n' "$name" "$head" "$event" "$conclusion" "$path" "$expired"
}
check "a merge whose tree the PR's own run passed is a duplicate" 0 "duplicate=true" decide
check "...a guard workflow's too" 0 "duplicate=true" decide CATEGORY="# category: guard"
check "a release workflow is never skipped" 0 "duplicate=false" decide CATEGORY="# category: release"
check "...nor build" 0 "duplicate=false" decide CATEGORY="# category: build"
check "...nor deploy" 0 "duplicate=false" decide CATEGORY="# category: deploy"
check "...nor a workflow with no category line" 0 "duplicate=false" decide CATEGORY="name: CI"
check "a workflow that checks out the PR head never skips" 0 "checks out the pull request head" decide HEAD_CHECKOUT=yes
check "a pull_request run is never a duplicate" 0 "duplicate=false" decide EVENT=pull_request
check "a schedule run is never a duplicate" 0 "duplicate=false" decide EVENT=schedule
check "a push no merged PR explains runs CI" 0 "duplicate=false" decide MERGED_HEAD=
check "an unread tree runs CI" 0 "duplicate=false" decide PUSH_TREE=
check "an unread workflow path runs CI" 0 "duplicate=false" decide OWN_PATH=
check "no tested-tree artifact for this tree runs CI" 0 "duplicate=false" decide CANDIDATES=
check "an artifact recorded on an older base (another tree) does not count, whatever the API filter returned" 0 \
  "duplicate=false" decide CANDIDATES="$(cand name ceremony-tested-tree-bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)"
check "another PR's run on the same tree does not count" 0 "duplicate=false" decide CANDIDATES="$(cand head hx)"
check "a failed run does not count" 0 "duplicate=false" decide CANDIDATES="$(cand conclusion failure)"
check "a cancelled run does not count" 0 "duplicate=false" decide CANDIDATES="$(cand conclusion cancelled)"
check "another workflow's run does not count" 0 "duplicate=false" decide CANDIDATES="$(cand path .github/workflows/e2e.yml)"
check "a push run does not count" 0 "duplicate=false" decide CANDIDATES="$(cand event push)"
check "an expired artifact does not count" 0 "duplicate=false" decide CANDIDATES="$(cand expired true)"
check "one good candidate among others is enough" 0 "duplicate=true" \
  decide CANDIDATES="$(cand conclusion failure)
$GOOD"

# ---- the action -----------------------------------------------------------------
# The stub serves JSON and applies the --jq filter the script passes, with the
# script's environment, so the filters themselves are under test.
mkdir -p "$TMP/stub"
cat >"$TMP/stub/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_RECORD"
[ -n "${GH_FAIL_ALL:-}" ] && exit 1
filter=""
args=("$@")
for ((i = 0; i < ${#args[@]}; i++)); do
  [ "${args[$i]}" = --jq ] && filter="${args[$((i + 1))]}"
done
case "$*" in
  *"git/commits/"*) json="{\"tree\":{\"sha\":\"${GH_TREE}\"}}" ;;
  *"contents/.github/workflows/ci.yml"*) printf '%b' "$GH_WORKFLOW"; exit 0 ;;
  *"/commits/"*"/pulls"*) json="$GH_PULLS" ;;
  *"actions/artifacts"*) json="$GH_ARTIFACTS" ;;
  *"actions/runs/901"*) json="$GH_RUN" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
if [ -n "$filter" ]; then jq -r "$filter" <<<"$json"; else printf '%s\n' "$json"; fi
STUB
chmod +x "$TMP/stub/gh"
PULLS_OK='[{"merged_at":"2026-12-10T10:00:00Z","merge_commit_sha":"m1","head":{"sha":"hd"}}]'
art() { printf '{"artifacts":[{"name":"ceremony-tested-tree-%s","expired":false,"workflow_run":{"id":901,"head_sha":"hd"}}]}' "$1"; }
tree() { # $1 = event; rest = env → the action's stdout, then its outputs
  local event="$1"
  shift
  : >"$TMP/record"
  : >"$TMP/out"
  env PATH="$TMP/stub:$PATH" GH_RECORD="$TMP/record" GITHUB_REPOSITORY=o/r \
    GITHUB_EVENT_NAME="$event" GITHUB_SHA=m1 GITHUB_OUTPUT="$TMP/out" RUNNER_TEMP="$TMP" \
    GITHUB_WORKFLOW_REF="o/r/.github/workflows/ci.yml@refs/heads/main" \
    GH_TREE="$TREE" GH_WORKFLOW='# category: test\nname: CI\n' GH_PULLS="$PULLS_OK" \
    GH_ARTIFACTS="$(art "$TREE")" GH_RUN='{"event":"pull_request","conclusion":"success","path":".github/workflows/ci.yml"}' \
    "$@" bash "$ROOT/actions/tested-tree/run.sh" && cat "$TMP/out"
}
check "a pull_request run records the merge ref's tree" 0 "record=$TREE" tree pull_request
check "...in a file the artifact uploads" 0 "tree $TREE" cat "$TMP/ceremony-tested-tree.txt"
check "...and never answers duplicate" 0 "duplicate=false" cat "$TMP/out"
check "...reading only the merge commit" 0 "api repos/o/r/git/commits/m1 --jq .tree.sha" cat "$TMP/record"
tree pull_request GH_TREE= >/dev/null
check_absent "an unread merge tree records nothing" 0 "record=" cat "$TMP/out"
tree pull_request GH_TREE="not-a-tree" >/dev/null
check_absent "...nor does an answer that is not a tree SHA" 0 "record=" cat "$TMP/out"
check "a merge the PR's own run passed skips" 0 "duplicate=true" tree push
check "...read at the pushed commit's workflow text" 0 "contents/.github/workflows/ci.yml?ref=m1" cat "$TMP/record"
check "a release workflow runs" 0 "duplicate=false" tree push GH_WORKFLOW='# category: release\n'
check "a workflow that checks out the PR head runs" 0 "duplicate=false" \
  tree push GH_WORKFLOW='# category: test\n      - with:\n          ref: ${{ github.event.pull_request.head.sha }}\n'
check "an artifact recorded on an older base runs, even when the API's name filter lets it through" 0 \
  "duplicate=false" tree push GH_ARTIFACTS="$(art bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb)"
check "a commit in an open, unmerged PR runs" 0 "duplicate=false" \
  tree push GH_PULLS='[{"merged_at":null,"merge_commit_sha":"m1","head":{"sha":"hd"}}]'
check "a PR that merged another commit (the push only contains it) runs" 0 "duplicate=false" \
  tree push GH_PULLS='[{"merged_at":"2026-12-10T10:00:00Z","merge_commit_sha":"m0","head":{"sha":"hd"}}]'
check "a moved base (no artifact for this tree) runs" 0 "duplicate=false" tree push GH_ARTIFACTS='{"artifacts":[]}'
check "a direct push runs" 0 "duplicate=false" tree push GH_PULLS='[]'
check "a red PR run runs" 0 "duplicate=false" \
  tree push GH_RUN='{"event":"pull_request","conclusion":"failure","path":".github/workflows/ci.yml"}'
check "every read failing runs CI, and the job stays green" 0 "duplicate=false" tree push GH_FAIL_ALL=1
check "a schedule run never skips" 0 "duplicate=false" tree schedule

# ---- the wiring: the guide's snippet and ceremony's own CI --------------------
GUIDE="$ROOT/docs/CONSUMERS.md"
CI="$ROOT/.github/workflows/ci.yml"
block_after() {
  awk -v lead="$1" '$0 ~ lead { armed = 1; next }
       armed && /^```yaml$/ { inblock = 1; next }
       inblock && /^```$/ { exit }
       inblock' "$GUIDE"
}
block_after '^jobs that need nothing else\. The post-merge duplicate is skipped:$' >"$TMP/wiring.yml"
check "the guide wires the tested-tree job" 0 "uses: heavy-duty/ceremony/actions/tested-tree@<pinned-tag>" cat "$TMP/wiring.yml"
# gating_faults FILE → one line per job that breaks the rules, nothing when sound:
#   a job whose if: drops success() (!cancelled/always) must need tested-tree alone;
#   tested-tree itself must carry continue-on-error: true.
gating_faults() {
  awk '
    function flush() {
      if (job == "") return
      if (job == "tested-tree" && !coe) print job ": no continue-on-error: true"
      if (relaxed && needs != "tested-tree") print job ": drops success() but needs [" needs "]"
    }
    /^jobs:/ { on = 1; next }
    on && /^  [a-z][a-z0-9_-]*:$/ { flush(); job = $1; sub(/:$/, "", job); needs = ""; relaxed = 0; coe = 0; next }
    on && /^    needs: / { needs = $0; sub(/^    needs: /, "", needs); gsub(/[][ ]/, "", needs) }
    on && /^    if: .*(!cancelled\(\)|always\(\))/ { relaxed = 1 }
    on && /^    continue-on-error: true/ { coe = 1 }
    END { flush() }' "$1"
}
printf 'jobs:\n' >"$TMP/guide-jobs.yml"
cat "$TMP/wiring.yml" >>"$TMP/guide-jobs.yml"
check "the guide's snippet gates soundly" 0 "" gating_faults "$TMP/guide-jobs.yml"
check "...and the lint sees it: the snippet says !cancelled() on a tested-tree-only root job" 0 \
  "if: \${{ !cancelled() && github.event.pull_request.draft != true && needs.tested-tree.outputs.duplicate != 'true' }}" \
  cat "$TMP/wiring.yml"
cat >"$TMP/aggregator.yml" <<'YML'
jobs:
  all-green:
    needs: [lint, test, tested-tree]
    if: ${{ !cancelled() && needs.tested-tree.outputs.duplicate != 'true' }}
YML
check "an aggregator that drops success() over other needs is caught" 0 "all-green: drops success() but needs [lint,test,tested-tree]" \
  gating_faults "$TMP/aggregator.yml"
sed '/^    continue-on-error: true$/d' "$CI" >"$TMP/ci-no-coe.yml"
check "a tested-tree job without continue-on-error is caught" 0 "tested-tree: no continue-on-error: true" \
  gating_faults "$TMP/ci-no-coe.yml"
check "ceremony's own CI gates soundly" 0 "" gating_faults "$CI"
# Every job of ceremony's CI but tested-tree is a tied root job or runs on
# pull requests only; and every tied job keeps !cancelled(), whose loss would
# let a failed tested-tree skip a required check.
untied() {
  awk '
    function flush() {
      if (job == "" || job == "tested-tree" || pronly) return
      if (!(needs == "tested-tree" && relaxed && dup)) print job
    }
    /^jobs:/ { on = 1; next }
    on && /^  [a-z][a-z0-9_-]*:$/ { flush(); job = $1; sub(/:$/, "", job); needs = ""; relaxed = 0; dup = 0; pronly = 0; next }
    on && /^    needs: / { needs = $0; sub(/^    needs: /, "", needs); gsub(/[][ ]/, "", needs) }
    on && /^    if: .*!cancelled\(\)/ { relaxed = 1 }
    on && /^    if: .*needs\.tested-tree\.outputs\.duplicate != .true./ { dup = 1 }
    on && /^    if: github\.event_name == .pull_request./ { pronly = 1 }
    END { flush() }' "$1"
}
check "every job of ceremony's CI is tied to tested-tree or runs on pull requests only" 0 "" untied "$CI"
sed 's/!cancelled() && //' "$CI" >"$TMP/ci-no-cancelled.yml"
check "...and dropping !cancelled() from them is caught" 0 "test" untied "$TMP/ci-no-cancelled.yml"
check "ceremony's CI runs the base branch's copy of the action, not the PR's" 0 \
  "uses: ./ceremony-base/actions/tested-tree" cat "$CI"
check "...checked out at the base" 0 "ref: \${{ github.event.pull_request.base.sha || github.sha }}" cat "$CI"
check "the action uploads with a SHA-pinned upload-artifact" 0 "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2" \
  cat "$ROOT/actions/tested-tree/action.yml"
check "neither of the action's steps can fail the job" 0 "2" grep -c '^      continue-on-error: true$' "$ROOT/actions/tested-tree/action.yml"
check "the action checks out nothing" 1 "" grep -n checkout "$ROOT/actions/tested-tree/action.yml" "$ROOT/actions/tested-tree/run.sh"
check "the guide names the jobs that must not be tied" 0 "**Jobs that must not be tied**" cat "$GUIDE"

summary
