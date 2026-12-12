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
GOOD="hd pull_request success .github/workflows/ci.yml false"
decide() { # KEY=VALUE... over a push whose merged PR passed this workflow on its tree
  env EVENT=push CATEGORY="# category: test" PUSH_TREE=t1 MERGED_HEAD=hd \
    OWN_PATH=.github/workflows/ci.yml CANDIDATES="$GOOD" "$@" bash "$ROOT/lib/tested-tree.sh"
}
check "a merge whose tree the PR's own run passed is a duplicate" 0 "duplicate=true" decide
check "...a guard workflow's too" 0 "duplicate=true" decide CATEGORY="# category: guard"
check "a release workflow is never skipped" 0 "duplicate=false" decide CATEGORY="# category: release"
check "...nor build" 0 "duplicate=false" decide CATEGORY="# category: build"
check "...nor deploy" 0 "duplicate=false" decide CATEGORY="# category: deploy"
check "...nor a workflow with no category line" 0 "duplicate=false" decide CATEGORY="name: CI"
check "a pull_request run is never a duplicate" 0 "duplicate=false" decide EVENT=pull_request
check "a schedule run is never a duplicate" 0 "duplicate=false" decide EVENT=schedule
check "a push no merged PR explains runs CI" 0 "duplicate=false" decide MERGED_HEAD=
check "an unread tree runs CI" 0 "duplicate=false" decide PUSH_TREE=
check "an unread workflow path runs CI" 0 "duplicate=false" decide OWN_PATH=
check "no tested-tree artifact for this tree (the base moved) runs CI" 0 "duplicate=false" decide CANDIDATES=
check "another PR's run on the same tree does not count" 0 "duplicate=false" \
  decide CANDIDATES="hx pull_request success .github/workflows/ci.yml false"
check "a failed run does not count" 0 "duplicate=false" \
  decide CANDIDATES="hd pull_request failure .github/workflows/ci.yml false"
check "a cancelled run does not count" 0 "duplicate=false" \
  decide CANDIDATES="hd pull_request cancelled .github/workflows/ci.yml false"
check "another workflow's run does not count" 0 "duplicate=false" \
  decide CANDIDATES="hd pull_request success .github/workflows/e2e.yml false"
check "a push run does not count" 0 "duplicate=false" \
  decide CANDIDATES="hd push success .github/workflows/ci.yml false"
check "an expired artifact does not count" 0 "duplicate=false" \
  decide CANDIDATES="hd pull_request success .github/workflows/ci.yml true"
check "one good candidate among others is enough" 0 "duplicate=true" \
  decide CANDIDATES="hd pull_request failure .github/workflows/ci.yml false
$GOOD"

# ---- the action -----------------------------------------------------------------
mkdir -p "$TMP/stub"
cat >"$TMP/stub/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_RECORD"
[ -n "${GH_FAIL_ALL:-}" ] && exit 1
case "$*" in
  *"git/commits/"*) echo "${GH_TREE-aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa}" ;;
  *"contents/.github/workflows/ci.yml"*) printf '%s\nname: CI\n' "${GH_CATEGORY:-# category: test}" ;;
  *"/commits/"*"/pulls"*) printf '%s\n' "${GH_MERGED_HEAD-hd}" ;;
  *"actions/artifacts"*) printf '%s\n' "${GH_ARTIFACTS-901 hd false}" ;;
  *"actions/runs/901"*) echo "${GH_RUN-pull_request success .github/workflows/ci.yml}" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
STUB
chmod +x "$TMP/stub/gh"
tree() { # $1 = event; rest = env → the action's stdout, then its outputs
  local event="$1"
  shift
  : >"$TMP/record"
  : >"$TMP/out"
  env PATH="$TMP/stub:$PATH" GH_RECORD="$TMP/record" GITHUB_REPOSITORY=o/r \
    GITHUB_EVENT_NAME="$event" GITHUB_SHA=m1 GITHUB_OUTPUT="$TMP/out" RUNNER_TEMP="$TMP" \
    GITHUB_WORKFLOW_REF="o/r/.github/workflows/ci.yml@refs/heads/main" "$@" \
    bash "$ROOT/actions/tested-tree/run.sh" && cat "$TMP/out"
}
check "a pull_request run records the merge ref's tree" 0 "record=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" tree pull_request
check "...in a file the artifact uploads" 0 "tree aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" cat "$TMP/ceremony-tested-tree.txt"
check "...and never answers duplicate" 0 "duplicate=false" cat "$TMP/out"
check "...reading only the merge commit" 0 "api repos/o/r/git/commits/m1 --jq .tree.sha" cat "$TMP/record"
tree pull_request GH_TREE= >/dev/null
check_absent "an unread merge tree records nothing" 0 "record=" cat "$TMP/out"
tree pull_request GH_TREE="not-a-tree" >/dev/null
check_absent "...nor does an answer that is not a tree SHA" 0 "record=" cat "$TMP/out"
check "a merge the PR's own run passed skips" 0 "duplicate=true" tree push
check "...read at the pushed commit's category line" 0 "contents/.github/workflows/ci.yml?ref=m1" cat "$TMP/record"
check "a release workflow runs" 0 "duplicate=false" tree push GH_CATEGORY="# category: release"
check "a moved base (no artifact for this tree) runs" 0 "duplicate=false" tree push GH_ARTIFACTS=
check "a direct push runs" 0 "duplicate=false" tree push GH_MERGED_HEAD=
check "a red PR run runs" 0 "duplicate=false" tree push GH_RUN="pull_request failure .github/workflows/ci.yml"
check "every read failing runs CI, and the job stays green" 0 "duplicate=false" tree push GH_FAIL_ALL=1
check "a schedule run never skips" 0 "duplicate=false" tree schedule

# ---- the guide's wiring ----------------------------------------------------------
GUIDE="$ROOT/docs/CONSUMERS.md"
block_after() {
  awk -v lead="$1" '$0 ~ lead { armed = 1; next }
       armed && /^```yaml$/ { inblock = 1; next }
       inblock && /^```$/ { exit }
       inblock' "$GUIDE"
}
block_after '^post-merge duplicate is skipped:$' >"$TMP/wiring.yml"
check "the guide wires the tested-tree job" 0 "uses: heavy-duty/ceremony/actions/tested-tree@<pinned-tag>" cat "$TMP/wiring.yml"
check "...which never fails the run" 0 "continue-on-error: true" cat "$TMP/wiring.yml"
check "...and a test job that runs unless the answer is true, even when the job failed" 0 \
  "if: \${{ !cancelled() && github.event.pull_request.draft != true && needs.tested-tree.outputs.duplicate != 'true' }}" \
  cat "$TMP/wiring.yml"
check "the action uploads with a SHA-pinned upload-artifact" 0 "actions/upload-artifact@cf430e030ddbb5b0abf93d22962f4752f3646cd9 # v7.0.2" \
  cat "$ROOT/actions/tested-tree/action.yml"
check "the action checks out nothing" 1 "" grep -n checkout "$ROOT/actions/tested-tree/action.yml" "$ROOT/actions/tested-tree/run.sh"
check "ceremony's own CI wires it" 0 "./actions/tested-tree" cat "$ROOT/.github/workflows/ci.yml"
untied() { # jobs of ceremony's CI that would run on a duplicate push
  awk '/^jobs:/ { on = 1; next }
       on && /^  [a-z][a-z-]*:$/ { if (job != "" && job != "tested-tree:" && !tied) print job; job = $1; tied = 0; next }
       on && /needs\.tested-tree\.outputs\.duplicate != .true./ { tied = 1 }
       on && /github\.event_name == .pull_request./ { tied = 1 }
       END { if (job != "" && job != "tested-tree:" && !tied) print job }' "$ROOT/.github/workflows/ci.yml"
}
check "every job of ceremony's CI skips a duplicate push or runs on pull requests only" 0 "" untied

summary
