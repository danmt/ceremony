#!/usr/bin/env bash
# Contract tests for the maintainer merge gate (#652): labels.conf's
# maintainer=, maintainer_merge= and maintainer_merge_release= readers, the
# pure decision in lib/merge-gate.sh, and bin/ceremony-merge-gate against a
# stubbed gh. set -u, not -e: failures are behavior for the harness to inspect.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
. "$ROOT/test/harness.sh"
# shellcheck source=lib/merge-gate.sh
. "$ROOT/lib/merge-gate.sh"

CMD="$ROOT/bin/ceremony-merge-gate"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

conf() { printf '%s\n' "panel=a b" "triage-actors=t" "$@" >"$TMP/labels.conf"; }
settings() { # → the three values, after conf_merge_settings
  conf_merge_settings "$TMP/labels.conf" || return
  printf 'maintainers=%s merge=%s release=%s\n' "${MAINTAINERS[*]-}" "$MAINTAINER_MERGE" "$MAINTAINER_MERGE_RELEASE"
}

# --- the settings -------------------------------------------------------------

conf
check "no lines: nobody, both dials off" 0 "maintainers= merge=off release=off" settings
conf "maintainer=maint-bot"
check "a maintainer alone opens nothing" 0 "maintainers=maint-bot merge=off release=off" settings
conf "maintainer=maint-bot" "maintainer_merge=squash"
check "maintainer_merge alone opens ordinary PRs" 0 "merge=squash release=off" settings
conf "maintainer=maint-bot" "maintainer_merge_release=merge"
check "maintainer_merge_release alone opens release PRs" 0 "merge=off release=merge" settings
conf "maintainer=maint-bot danmt" "maintainer_merge=rebase" "maintainer_merge_release=rebase"
check "several maintainers, both dials" 0 "maintainers=maint-bot danmt merge=rebase release=rebase" settings
conf "maintainer=maint-bot" "maintainer_merge="
check "an empty dial is off" 0 "merge=off" settings
conf "maintainer=maint-bot" "maintainer_merge=on"
check "a value outside the closed set is refused" 1 "maintainer_merge must be one of: off, merge, squash, rebase (got 'on')" settings
conf "maintainer=maint-bot" "maintainer_merge_release=yes"
check "...for the release dial too" 1 "maintainer_merge_release must be one of" settings
conf "maintainer_merge=squash"
check "a dial on with no maintainer is refused" 1 "no maintainer= line names the maintainer" settings
conf "maintainer=maint-bot" "maintainer_merge=squash" "maintainer_merge=merge"
check "a duplicate dial is refused" 1 "duplicate maintainer_merge= line" settings
conf "maintainer=maint-bot" "maintainer=other"
check "a duplicate maintainer= line is refused" 1 "duplicate maintainer= line" settings
conf "maintainer=maint_bot"
check "a malformed login is refused" 1 "malformed maintainer login 'maint_bot'" settings
conf "maintainer_merge_releasex=merge" "maintainer=m" "maintainer_merge=off"
check "a longer key is not the release dial" 0 "release=off" settings

# --- the decision ---------------------------------------------------------------

conf "maintainer=maint-bot" "maintainer_merge=squash" "maintainer_merge_release=off"
conf_merge_settings "$TMP/labels.conf"
gate() { # SENDER LABELS(;-separated) [PR_STATE DRAFT HEAD APPROVED CI_AT_HEAD]
  SENDER="$1" LABELS="$(tr ';' '\n' <<<"$2")" PR_STATE="${3-open}" DRAFT="${4-false}" \
    HEAD_SHA="${5-H1}" APPROVED_SHA="${6-H1}" CI_AT_HEAD="${7-pass}" merge_gate_decide
}
check "CI that is not mergeable at the head refuses, whatever the label says" 0 \
  "REFUSE	maintainer_merge	squash	CI at H1 is not mergeable: its checks are FAILURE" \
  gate maint-bot 'state:needs-human' open false H1 H1 "its checks are FAILURE"
check "an ungraded head refuses" 0 "CI at H1 is not mergeable: it was not graded" \
  gate maint-bot 'state:needs-human' open false H1 H1 ""
check "the maintainer on a converged ordinary PR merges with the dial's method" 0 "MERGE	maintainer_merge	squash" \
  gate maint-bot 'state:needs-human;enhancement'
check "another identity is refused" 0 "REFUSE	maintainer_merge	squash	someone is not this repository's maintainer" \
  gate someone 'state:needs-human'
check "no sender is refused" 0 "(nobody) is not this repository's maintainer" gate '' 'state:needs-human'
check "a release PR reads the release dial, which is off" 0 "REFUSE	maintainer_merge_release	off	maintainer_merge_release is off: the operator merges" \
  gate maint-bot 'state:needs-human;release'
check "a PR not at state:needs-human is refused" 0 "not at state:needs-human" gate maint-bot 'state:needs-review'
check "a closed PR is refused" 0 "the pull request is closed, not open" gate maint-bot 'state:needs-human' closed
check "a draft is refused" 0 "the pull request is a draft" gate maint-bot 'state:needs-human' open true
check "a push since the approval is refused" 0 "approved H0 but the head is now H1" \
  gate maint-bot 'state:needs-human' open false H1 H0
check "the head the maintainer judged merges" 0 "MERGE" gate maint-bot 'state:needs-human' open false H1 H1
check "an approval naming no head is refused, never read as any head" 0 "names no head" \
  gate maint-bot 'state:needs-human' open false H1 ''
check "the label match is whole: release-flow is not release" 0 "MERGE	maintainer_merge	squash" \
  gate maint-bot 'state:needs-human;release-flow'

conf "maintainer=maint-bot" "maintainer_merge_release=merge"
conf_merge_settings "$TMP/labels.conf"
check "the release dial alone merges release PRs" 0 "MERGE	maintainer_merge_release	merge" gate maint-bot 'state:needs-human;release'
check "...and never ordinary ones" 0 "REFUSE	maintainer_merge	off" gate maint-bot 'state:needs-human'

conf
conf_merge_settings "$TMP/labels.conf"
check "the default conf refuses everyone" 0 "REFUSE" gate maint-bot 'state:needs-human'

# --- the command ------------------------------------------------------------------

mkdir -p "$TMP/bin" "$TMP/fix"
cat >"$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_FIX/calls"
case "$1 $2" in
  "api graphql")
    if [ -f "$GH_FIX/suites.err" ]; then cat "$GH_FIX/suites.err" >&2; exit 1; fi
    # A ci=push fixture (suites.auto) with no check suites at the head gets
    # them from the rollup, as GitHub reports them: one suite per workflow,
    # run from the file whose `name:` the rollup's workflowName is (a path
    # when unnamed). A fixture that gives its own suites keeps them.
    if [ ! -f "$GH_FIX/suites.auto" ] ||
       ! jq -e '(.data.repository.pullRequest.commits.nodes[0].commit.checkSuites.nodes // []) == []' "$GH_FIX/suites.json" >/dev/null; then
      cat "$GH_FIX/suites.json"; exit
    fi
    jq -c --slurpfile r "$GH_FIX/rollup.json" '
      (.data.repository.workflows.entries // []) as $wf
      | def file_of($w): if ($w | startswith(".github/")) then $w
          else ([$wf[] | select((.object.text // "") | test("(^|\n)name: " + $w + "\n")) | .path] | first)
               // (".github/workflows/" + ($w | ascii_downcase) + ".yml") end;
      .data.repository.pullRequest.commits.nodes[0].commit.checkSuites.nodes =
        [ ($r[0].statusCheckRollup // []) | map(select((.workflowName // "") != "")) | group_by(.workflowName)[]
          | (map(.) | group_by(.name) | map(max_by(.startedAt))) as $runs
          | {status: (if any($runs[]; (.status // "COMPLETED") != "COMPLETED") then "IN_PROGRESS" else "COMPLETED" end),
             conclusion: null, createdAt: $runs[0].startedAt, app: {slug: "github-actions"},
             workflowRun: {event: "pull_request", file: {path: file_of($runs[0].workflowName)}},
             checkRuns: {totalCount: ($runs | length), nodes: [$runs[]
               | {status: (.status // "COMPLETED"), conclusion: (if (.conclusion // "") == "" then null else .conclusion end)}]}} ]
      ' "$GH_FIX/suites.json" ;;
  "pr view")
    if [ -f "$GH_FIX/rollup.err" ]; then cat "$GH_FIX/rollup.err" >&2; exit 1; fi
    cat "$GH_FIX/rollup.json" ;;
  api*)
    if [ -f "$GH_FIX/pull.err" ]; then cat "$GH_FIX/pull.err" >&2; exit 1; fi
    cat "$GH_FIX/pull.json" ;;
  *) exit 64 ;;
esac
STUB
chmod +x "$TMP/bin/gh"
pull() { printf '%s' "$1" >"$TMP/fix/pull.json"; rm -f "$TMP/fix/pull.err"; }
rollup() { # entries
  printf '{"statusCheckRollup":%s}' "$1" >"$TMP/fix/rollup.json"
  rm -f "$TMP/fix/rollup.err"
}
# Under ci=push the gate reads the head's arrival, the waiver and the default
# branch's housekeeping workflows from the suites query too.
PUSH_FACTS="$(jq -cn '{data: {repository: {
  workflows: {entries: [
    {path: ".github/workflows/housekeeping.yml", object: {text: "# category: housekeeping\nname: housekeeping\non:\n  pull_request_target:\n"}},
    {path: ".github/workflows/labeler.yml", object: {text: "# category: housekeeping\nname: Labeler\non:\n  pull_request_target:\n"}},
    {path: ".github/workflows/sync.yml", object: {text: "# category: housekeeping\non:\n  pull_request_target:\n"}},
    {path: ".github/workflows/ci.yml", object: {text: "# category: test\nname: CI\non:\n  pull_request:\n"}}]},
  pullRequest: {createdAt: "2026-12-10T09:00:00Z", updatedAt: "2026-12-10T10:00:00Z", headRefOid: "H1", labels: {nodes: []}, waivers: {nodes: []},
    pushes: {nodes: []}, timelineItems: {nodes: []},
    commits: {nodes: [{commit: {oid: "H1", committedDate: "2026-12-10T10:00:00Z",
      checkSuites: {totalCount: 0, nodes: []}, status: {contexts: []}}}]}}}}}')"
push_facts() { jq -c "${1:-.}" "${@:2}" <<<"$PUSH_FACTS" >"$TMP/fix/suites.json"; rm -f "$TMP/fix/suites.err"; touch "$TMP/fix/suites.auto"; }
NO_CI='.data.repository.workflows.entries |= map(select(.path != ".github/workflows/ci.yml"))' 
push_facts
# shellcheck disable=SC2016 # a jq filter, not shell
PUSH_WAIVED='.data.repository.pullRequest |= (.labels = {nodes: [{name: "ci:waived"}]}
  | .waivers = {nodes: [{createdAt: $at, actor: {__typename: $t, login: $who}, label: {name: "ci:waived"}}]})'
SKIPS='[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"CI","name":"lint","conclusion":"NEUTRAL","startedAt":"2026-12-10T10:00:00Z"}]'

rollup '[{"workflowName":"CI","name":"test","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
run_gate() { env PATH="$TMP/bin:$PATH" GH_FIX="$TMP/fix" LABELS_CONF="$TMP/labels.conf" bash "$CMD" "$@"; }
# Every call names the head it judged unless a row is about --head itself.

conf "maintainer=maint-bot" "maintainer_merge=squash"
pull '{"state":"open","draft":false,"head":{"sha":"H1"},"labels":[{"name":"state:needs-human"}]}'
check "the command answers merge with exit 0" 0 "ceremony-merge-gate: merge: merge-approved by maint-bot under maintainer_merge=squash" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
json() { run_gate --repo o/r --pr 3 --sender maint-bot --head H1 --format json | jq -r "$1"; }
check "--format json carries the verdict" 0 "merge" json .verdict
check "...the setting" 0 "maintainer_merge" json .setting
check "...the method to merge with" 0 "squash" json .method
check "...and the head to merge with (the merge API's sha)" 0 "H1" json .head_sha
check "a refusal exits 1" 1 "ceremony-merge-gate: refuse: intruder is not" run_gate --repo o/r --pr 3 --sender intruder --head H1
check "a stale --head exits 1" 1 "approved H0" run_gate --repo o/r --pr 3 --sender maint-bot --head H0
pull '{"state":"open","draft":true,"head":{"sha":"H1"},"labels":[{"name":"state:needs-human"}]}'
check "the draft fact comes from the PR" 1 "is a draft" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
printf 'gh: Server Error (HTTP 502)\n' >"$TMP/fix/pull.err"
check "an unreadable PR is no verdict (exit 2)" 2 "cannot read pull request #3" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
pull '{"state":"open","head":{"sha":"H1"},"labels":[]}'
check "a PR missing its facts is no verdict" 2 "missing its state, draft or head" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
conf "maintainer_merge=squash"
check "a malformed conf is no verdict" 2 "cannot read the merge settings" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
conf "maintainer=maint-bot"
check "--sender is required" 2 "--sender is required" run_gate --repo o/r --pr 3
check "--head is required" 2 "--head is required" run_gate --repo o/r --pr 3 --sender maint-bot
check "--pr must be a number" 2 "--pr must be" run_gate --repo o/r --pr x --sender maint-bot --head H1

# CI at the head, graded by the command itself (#645).
conf "maintainer=maint-bot" "maintainer_merge=squash"
pull '{"state":"open","draft":false,"head":{"sha":"H1"},"labels":[{"name":"state:needs-human"}]}'
: >"$TMP/fix/calls"
run_gate --repo o/r --pr 3 --sender maint-bot --head H1 >/dev/null
check "ci=push grades the check rollup at the head" 0 "pr view 3 -R o/r --json statusCheckRollup" cat "$TMP/fix/calls"
rollup '[{"workflowName":"CI","name":"test","conclusion":"FAILURE","startedAt":"2026-12-10T10:00:00Z"}]'
check "ci=push: a check gone red since the label refuses" 1 "CI at H1 is not mergeable: its checks are FAILURE" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","status":"IN_PROGRESS","conclusion":"","startedAt":"2026-12-10T10:00:00Z"}]'
check "ci=push: a check still running refuses" 1 "its checks are PENDING" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"housekeeping","name":"labels","conclusion":"CANCELLED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"CI","name":"test","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "ci=push: the housekeeping caller's own runs are not graded" 0 "merge" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"housekeeping","name":"release-label","conclusion":"FAILURE","startedAt":"2026-12-10T10:00:00Z"}]'
check "ci=push: its guards are" 1 "its checks are FAILURE" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
at() { env NOW_EPOCH="$(date -u -d "$1" +%s)" PATH="$TMP/bin:$PATH" GH_FIX="$TMP/fix" LABELS_CONF="$TMP/labels.conf" \
  bash "$CMD" --repo o/r --pr 3 --sender maint-bot --head H1; }
at_merged() { at "$1" 2>&1; }
rollup '[]'
check "ci=push: no checks at all, with a covered PR workflow on the default branch, holds" 1 \
  "missing: no covered pull-request workflow of the default branch has reported at the head" at 2026-12-10T10:14:59Z
check "...for as long as it lasts: no grace" 1 "missing: no covered pull-request workflow" at 2026-12-12T10:00:00Z
for shape in 'del(.data.repository.workflows)' '.data.repository.workflows = {}' '.data.repository.workflows.entries = null'; do
  push_facts "$shape"
  check "an unread workflows tree ($shape) holds: what must report is unknown" 1 "the default branch's workflows were not read" \
    at 2026-12-12T10:00:00Z
done
push_facts '.data.repository.workflows = null'
check "...but no .github/workflows at all is nothing covered: the grace, then a pass" 0 "merge" at 2026-12-12T10:00:00Z
push_facts '.data.repository.workflows.entries = [{path: ".github/workflows/ci.yml", object: {text: null}}]'
check "an unreadable workflow file with no checks holds (M1): what it covers is unknown" 1 "is pending" at 2026-12-12T10:00:00Z
push_facts
rollup '[{"context":"DCO","state":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"Lint","name":"lint","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "one green non-CI check while every covered workflow is missing holds as missing (a paths-ignored docs PR)" 1 \
  "missing: no covered pull-request workflow" at 2026-12-12T10:00:00Z
push_facts "$PUSH_WAIVED" --arg at 2026-12-10T10:30:00Z --arg t User --arg who maint-bot
check "...and ci:waived does not lift missing under ci=push" 1 "missing: no covered pull-request workflow" at 2026-12-12T10:00:00Z
push_facts
rollup '[{"context":"DCO","state":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"CI","name":"test","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...a covered workflow that reported is enough" 0 "merge" at 2026-12-12T10:00:00Z
push_facts '.data.repository.workflows.entries[3].object.text = "# category: test\non:\n  pull_request:\n"'
rollup '[{"workflowName":".github/workflows/ci.yml","name":"test","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...or, unnamed, by its path" 0 "merge" at 2026-12-12T10:00:00Z
push_facts
rollup '[{"context":"DCO","state":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"}]'
check "the covered CI skipped beside a green DCO check refuses: the green must be a covered workflow's" 1 "did not run" \
  at 2026-12-12T10:00:00Z
rollup '[{"workflowName":"Lint","name":"lint","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"}]'
check "...as does a green workflow the default branch does not cover" 1 "did not run" at 2026-12-12T10:00:00Z
push_facts "$PUSH_WAIVED" --arg at 2026-12-10T10:30:00Z --arg t User --arg who maint-bot
check "...which ci:waived lifts, as all-skipped" 0 "merge" at 2026-12-12T10:00:00Z
# A suite at the head, from the file $p, with one run concluding $k.
# shellcheck disable=SC2016 # a jq filter, not shell
AT_HEAD='.data.repository.pullRequest.commits.nodes[0].commit.checkSuites = {totalCount: 1, nodes: [{createdAt: "2026-12-10T10:00:00Z",
  status: "COMPLETED", conclusion: $k, app: {slug: "github-actions"}, workflowRun: {event: "pull_request", file: {path: $p}},
  checkRuns: {totalCount: 1, nodes: [{status: "COMPLETED", conclusion: $k}]}}]}'
push_facts '.data.repository.workflows.entries += [{path: ".github/workflows/build.yml", object: {text: "# category: build\nname: CI\non:\n  pull_request:\n"}}] | '"$AT_HEAD" \
  --arg p .github/workflows/build.yml --arg k SUCCESS
rollup '[{"workflowName":"CI","name":"build","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "a build workflow named as the covered one, green while the covered never ran, holds: matched by file, not name" 1 \
  "missing: no covered pull-request workflow" at 2026-12-12T10:00:00Z
push_facts '.data.repository.workflows.entries[3].object.text = "# category: test\nname: '"'it''s CI'"'\non:\n  pull_request:\n" | '"$AT_HEAD" \
  --arg p .github/workflows/ci.yml --arg k SUCCESS
rollup '[{"workflowName":"it'"'"'s CI","name":"test","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "an unusual name: still matches the covered workflow, by its file" 0 "merge" at 2026-12-12T10:00:00Z
push_facts "$AT_HEAD"' | .data.repository.pullRequest.commits.nodes[0].commit.checkSuites.nodes[0].workflowRun =
  {event: "pull_request", workflow: {name: "CI", resourcePath: "/o/r/actions/workflows/ci.yml"}}' --arg p x --arg k SUCCESS
rollup '[{"workflowName":"CI","name":"test","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...and a suite with no file path matches by its workflow's resourcePath" 0 "merge" at 2026-12-12T10:00:00Z
push_facts "$AT_HEAD" --arg p .github/workflows/ci.yml --arg k SKIPPED
rollup '[{"context":"DCO","state":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"}]'
check "...and a skipped covered suite there, beside a green DCO, refuses" 1 "did not run" at 2026-12-12T10:00:00Z

# The covered suites at the head, given apart from the rollup (#645 round 8):
# ci=push grades them as ci=ready does, without the ready-moment bound.
# suite FILE CREATED STATUS CONCLUSION RUN [TOTAL] → one suite; RUN is a
# check run's conclusion, RUN for one in progress, empty for none.
suite() {
  jq -cn --arg f "$1" --arg at "$2" --arg st "$3" --arg k "$4" --arg rk "$5" --argjson n "${6:-1}" '
    {createdAt: $at, status: $st, conclusion: (if $k == "" then null else $k end), app: {slug: "github-actions"},
     workflowRun: {event: "pull_request", file: {path: $f}},
     checkRuns: {totalCount: (if $rk == "" then 0 else $n end), nodes: (if $rk == "" then [] else
       [{status: (if $rk == "RUN" then "IN_PROGRESS" else "COMPLETED" end), conclusion: (if $rk == "RUN" then null else $rk end)}] end)}}'
}
# shellcheck disable=SC2016 # jq filters, not shell
TWO='.data.repository.workflows.entries += [{path: ".github/workflows/e2e.yml", object: {text: "# category: test\nname: E2E\non:\n  pull_request:\n"}}]'
# shellcheck disable=SC2016
SUITES='.data.repository.pullRequest.commits.nodes[0].commit.checkSuites = {totalCount: ($s | length), nodes: $s}'
suites() { # [jq filter] SUITE... → the fixture with these suites at the head and two covered workflows
  local f="$TWO | $SUITES"
  case "${1-}" in '|'*) f="$f $1"; shift ;; esac
  push_facts "$f" --argjson s "[$(IFS=,; echo "$*")]" --arg at 2026-12-10T10:30:00Z --arg t User --arg who maint-bot
}
WAIVED="| $PUSH_WAIVED"
CI=.github/workflows/ci.yml E2E=.github/workflows/e2e.yml T0=2026-12-10T10:00:00Z
GCI="$(suite $CI $T0 COMPLETED SUCCESS SUCCESS)" GE2E="$(suite $E2E $T0 COMPLETED SUCCESS SUCCESS)"
DCO='{"context":"DCO","state":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}'
CIOK='{"workflowName":"CI","name":"test","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}'
rollup "[$CIOK,$DCO]"
suites "$GCI" "$GE2E"
check "ci=push suites: every covered workflow green merges" 0 "merge" at 2026-12-12T10:00:00Z
suites "$GCI" "$(suite $E2E $T0 COMPLETED STARTUP_FAILURE '' 0)"
check "a covered startup failure (no runs, so not in the rollup) beside a green one refuses (3a, H3)" 1 \
  "a check suite at the head is red" at 2026-12-12T10:00:00Z
rollup "[$DCO]"
suites "$(suite $CI $T0 COMPLETED STARTUP_FAILURE '' 0)" "$GE2E"
check "a covered startup failure beside a green DCO refuses (3b)" 1 "is red" at 2026-12-12T10:00:00Z
suites "$WAIVED" "$(suite $CI $T0 COMPLETED STARTUP_FAILURE '' 0)" "$GE2E"
check "...and ci:waived never lifts red (3b, H2)" 1 "is red" at 2026-12-12T10:00:00Z
suites "$WAIVED" "$(suite $CI $T0 COMPLETED FAILURE '' 0)" "$GE2E"
check "...a failed suite with no runs either (H2)" 1 "is red" at 2026-12-12T10:00:00Z
suites "$WAIVED" "$(suite $CI $T0 COMPLETED ACTION_REQUIRED '' 0)" "$GE2E"
check "a fork run awaiting approval (no runs) holds, waived or not (3c, H2)" 1 "is pending" at 2026-12-12T10:00:00Z
rollup '[]'
suites "$(suite $CI $T0 COMPLETED ACTION_REQUIRED '' 0)"
check "...and with nothing in the rollup it is pending, never no CI after the grace (3d, H1)" 1 "is pending" at 2026-12-12T10:00:00Z
suites "$WAIVED" "$(suite $CI $T0 QUEUED '' '' 0)" "$GE2E"
check "a queued covered suite with no runs holds, and ci:waived does not lift pending (H1, H2)" 1 "is pending" at 2026-12-12T10:00:00Z
suites "$GCI" "$(suite $E2E $T0 IN_PROGRESS '' RUN)"
check "a covered suite running outside the rollup holds" 1 "is pending" at 2026-12-12T10:00:00Z
suites "$GCI" "$(suite $E2E $T0 COMPLETED SUCCESS SUCCESS 2)"
check "a covered suite whose runs were truncated holds" 1 "is pending" at 2026-12-12T10:00:00Z
rollup "[$CIOK,$DCO]"
suites "$GCI"
check "a covered workflow with no suite at the head holds as missing" 1 "missing: no covered pull-request workflow" at 2026-12-12T10:00:00Z
suites "$WAIVED" "$GCI"
check "...which ci:waived lifts, as under ci=ready: one covered green, the rest green" 0 "merge" at 2026-12-12T10:00:00Z
check "...with a warning" 0 "ci:waived lets it through" at 2026-12-12T10:00:00Z
suites "$WAIVED" "$(suite $CI $T0 COMPLETED SKIPPED SKIPPED)"
check "...but not with no covered green: skipped beside missing stays refused" 1 "did not run" at 2026-12-12T10:00:00Z
suites "$WAIVED"' | .data.repository.pullRequest.waivers.nodes[0].createdAt = "2026-12-10T09:59:00Z"' "$GCI"
check "...nor a waiver from before the head's first suite" 1 "missing: no covered" at 2026-12-12T10:00:00Z
suites "$(suite $CI $T0 COMPLETED SKIPPED SKIPPED)" "$(suite $E2E $T0 COMPLETED NEUTRAL NEUTRAL)"
check "every covered workflow skipped refuses, naming both" 1 "did not run (skipped or neutral): .github/workflows/ci.yml, .github/workflows/e2e.yml" at 2026-12-12T10:00:00Z
suites "$WAIVED" "$(suite $CI $T0 COMPLETED SKIPPED SKIPPED)" "$(suite $E2E $T0 COMPLETED NEUTRAL NEUTRAL)"
check "...which ci:waived lifts" 0 "merge" at 2026-12-12T10:00:00Z
# M2: the newest suite per file is its word, the worse on a same-second tie.
suites "$(suite $CI 2026-12-10T09:00:00Z COMPLETED FAILURE FAILURE)" "$GCI" "$GE2E"
check "the newest suite per file: a green rerun clears an older red" 0 "merge" at 2026-12-12T10:00:00Z
suites "$GCI" "$(suite $CI 2026-12-10T10:05:00Z COMPLETED SKIPPED SKIPPED)" "$GE2E"
check "...an older green under a newer skip is skipped" 1 "did not run" at 2026-12-12T10:00:00Z
suites "$GCI" "$(suite $CI $T0 COMPLETED FAILURE FAILURE)" "$GE2E"
check "...on a same-second tie the worse wins" 1 "is red" at 2026-12-12T10:00:00Z
suites "$(suite $CI $T0 COMPLETED FAILURE FAILURE)" "$GCI" "$GE2E"
check "...whichever comes first in the read (red before green)" 1 "is red" at 2026-12-12T10:00:00Z
suites '| .data.repository.pullRequest.timelineItems.nodes = [{createdAt: "2026-12-10T11:00:00Z"}]
  | .data.repository.workflows.entries |= map(if .path == ".github/workflows/ci.yml" or .path == ".github/workflows/e2e.yml"
      then .object.text += "    types: [opened, synchronize, reopened, ready_for_review]\n" else . end)' "$GCI" "$GE2E"
check "...and suites from before the ready moment count, on workflows ready bounds: no ready bound under ci=push" 0 "merge" \
  at 2026-12-12T10:00:00Z
# Under ci=push the ready moment plays no part, in the grade or the waiver.
suites '| .data.repository.pullRequest |= (.createdAt = null | .timelineItems.nodes = [])' "$GCI" "$GE2E"
check "no ready moment at all still grades under ci=push" 0 "merge" at 2026-12-12T10:00:00Z
suites "$WAIVED"' | .data.repository.pullRequest.timelineItems.nodes = [{createdAt: "2026-12-10T10:15:00Z"}]' "$GCI"
check "a waiver after a ready moment that came after the head lifts missing" 0 "merge" at 2026-12-12T10:00:00Z
suites "$WAIVED"' | .data.repository.pullRequest.timelineItems.nodes = [{createdAt: "2026-12-10T10:45:00Z"}]' "$GCI"
check "...and one before a later ready moment too: ci=push never asks the waiver to postdate ready" 0 "merge" at 2026-12-12T10:00:00Z
# A third-party app reporting neutral is a check that did not run.
NAPP="$(jq -cn '{createdAt: "2026-12-10T10:00:00Z", status: "COMPLETED", conclusion: "NEUTRAL", app: {slug: "codecov"},
  workflowRun: null, checkRuns: {totalCount: 1, nodes: [{status: "COMPLETED", conclusion: "NEUTRAL"}]}}')"
suites "$GCI" "$GE2E" "$NAPP"
check "a neutral third-party app beside covered green refuses, naming it" 1 "did not run (skipped or neutral): codecov" at 2026-12-12T10:00:00Z
suites "$WAIVED" "$GCI" "$GE2E" "$NAPP"
check "...until ci:waived" 0 "merge" at 2026-12-12T10:00:00Z
# Unknown coverage holds only for a file that could be covered.
for k in housekeeping release build deploy; do
  suites '| .data.repository.workflows.entries += [{path: ".github/workflows/x.yml", object: {text: "# category: '"$k"'\nname: X\non:\n  <<: *a\n"}}]' "$GCI" "$GE2E"
  check "an unparseable $k file does not hold the head" 0 "merge" at 2026-12-12T10:00:00Z
done
suites '| .data.repository.workflows.entries += [{path: ".github/workflows/x.yml", object: {text: "# category: test\nname: X\non:\n  <<: *a\n"}}]' "$GCI" "$GE2E"
check "...an unparseable test file does" 1 "is pending" at 2026-12-12T10:00:00Z
# M6: the suites must be the head's.
suites '| .data.repository.pullRequest.commits.nodes[0].commit.oid = "H0"' "$GCI" "$GE2E"
check "suites of another commit than the head hold" 1 "is pending" at 2026-12-12T10:00:00Z
suites '| .data.repository.pullRequest.headRefOid = "H2"' "$GCI" "$GE2E"
check "a head that moved under the grade holds" 1 "the head moved" at 2026-12-12T10:00:00Z
push_facts
rollup '[]'

push_facts "$NO_CI"
check "with no covered workflow, no checks at all waits 15 minutes from the head's arrival" 1 "no checks have reported yet" \
  at 2026-12-10T10:14:59Z
check "...then merges, with a warning (a behaviour change: it used to merge at once)" 0 "warning: #3 has no checks at all" \
  at_merged 2026-12-10T10:15:00Z
push_facts "$NO_CI"' | .data.repository.pullRequest.updatedAt = "2026-12-10T12:00:00Z"'
check "...an ordinary push of an old commit (opened 09:00, committed 10:00, pushed 12:00): the update dates it, and it holds" 1 \
  "no checks have reported yet" at 2026-12-10T12:00:30Z
push_facts '.data.repository.pullRequest.updatedAt = "2026-12-10T12:00:00Z"'
check "...with a covered workflow too" 1 "missing: no covered pull-request workflow" at 2026-12-10T12:00:30Z
push_facts "$NO_CI"' | .data.repository.pullRequest.pushes.nodes = [{createdAt: "2026-12-10T11:00:00Z", afterCommit: {oid: "H1"}}]'
check "...a force-push of the head restarts the wait" 1 "no checks have reported yet" at 2026-12-10T11:14:00Z
push_facts "$NO_CI"' | .data.repository.pullRequest.pushes.nodes = [{createdAt: "2026-12-10T11:00:00Z", afterCommit: {oid: "H0"}}]'
check "...one of another head does not" 0 "merge" at 2026-12-10T10:15:00Z
push_facts "$NO_CI"' | .data.repository.pullRequest |= (.commits.nodes[0].commit.committedDate = null | .createdAt = null | .updatedAt = null)'
check "...and an unread arrival holds" 1 "no checks have reported yet" at 2026-12-11T10:00:00Z
push_facts
rollup '[{"workflowName":"housekeeping","name":"labels","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"housekeeping","name":"refs-not-closing","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "ci=push: the housekeeping caller and its green guards alone are no CI: missing while CI is covered" 1 "missing: no covered pull-request workflow" \
  at 2026-12-10T10:14:59Z
rollup "$SKIPS"
check "ci=push: every check skipped refuses, naming what did not run" 1 "a check at the head did not run (skipped or neutral): .github/workflows/ci.yml" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"housekeeping","name":"labels","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...a green housekeeping run beside the skips does not count as a run" 1 "did not run" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"housekeeping","name":"release-label","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"housekeeping","name":"refs-not-closing","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...nor do the housekeeping guards' green verdicts" 1 "did not run" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"guards","name":"release-label","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
push_facts "$NO_CI"
rollup "$SKIPS"
check "with nothing covered, the rollup alone: every check skipped refuses" 1 "every check at the head skipped: nothing ran" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"guards","name":"release-label","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...but a check that shares a guard's name in another workflow is a run (nothing covered)" 0 "merge" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
push_facts
check "...though, with CI covered, its green is not the covered workflow's" 1 "did not run" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":".github/workflows/sync.yml","name":"sync","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...an unnamed housekeeping workflow, as the rollup names it by path, is not a run" 1 "did not run" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"Labeler","name":"label","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...nor a workflow the default branch marks housekeeping" 1 "did not run" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","conclusion":"SUCCESS","startedAt":"2026-12-10T09:00:00Z"},{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"}]'
check "...the newest entry per check is its word: an older green under a newer skip" 1 "did not run" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T10:00:00Z"},{"workflowName":"CI","name":"lint","conclusion":"SUCCESS","startedAt":"2026-12-10T10:00:00Z"}]'
check "...one that ran beside skips merges" 0 "merge" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup "$SKIPS"
push_facts "$PUSH_WAIVED" --arg at 2026-12-10T10:30:00Z --arg t User --arg who Maint-Bot
check "ci=push: the maintainer's ci:waived after the head arrived lets the skips through, with a warning" 0 \
  "a maintainer's ci:waived lets it through" at_merged 2026-12-10T11:00:00Z
push_facts "$PUSH_WAIVED" --arg at 2026-12-10T09:30:00Z --arg t User --arg who maint-bot
check "...not one from before the head arrived" 1 "did not run" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
push_facts "$PUSH_WAIVED"' | .data.repository.pullRequest.commits.nodes[0].commit.committedDate = "2026-12-10T08:00:00Z"' \
  --arg at 2026-12-10T11:00:00Z --arg t User --arg who maint-bot
rollup '[{"workflowName":"CI","name":"test","conclusion":"SKIPPED","startedAt":"2026-12-10T12:00:10Z"}]'
check "...nor one from before the earliest check at the head (waived 11:00, the head's checks at 12:00)" 1 "did not run" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup "$SKIPS"
push_facts "$PUSH_WAIVED" --arg at 2026-12-10T10:30:00Z --arg t Bot --arg who maint-bot
check "...nor an App's" 1 "did not run" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
push_facts "$PUSH_WAIVED" --arg at 2026-12-10T10:30:00Z --arg t User --arg who builder-bot
check "...nor anyone not the maintainer's" 1 "did not run" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
push_facts "$PUSH_WAIVED" --arg at 2026-12-10T10:30:00Z --arg t User --arg who maint-bot
rollup '[]'
check "...and never over no checks at all" 1 "missing: no covered pull-request workflow" at 2026-12-10T10:14:59Z
rollup '[{"workflowName":"CI","name":"test","conclusion":"FAILURE","startedAt":"2026-12-10T10:00:00Z"}]'
check "...nor red" 1 "its checks are FAILURE" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[{"workflowName":"CI","name":"test","status":"IN_PROGRESS","conclusion":"","startedAt":"2026-12-10T10:00:00Z"}]'
check "...nor pending" 1 "its checks are PENDING" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
push_facts
rollup '[{"workflowName":"CI","name":"test","conclusion":"ACTION_REQUIRED","startedAt":"2026-12-10T10:00:00Z"}]'
check "ci=push: a check waiting on approval holds" 1 "a check is waiting on approval" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[]'
printf 'gh: Server Error (HTTP 502)\n' >"$TMP/fix/suites.err"
check "ci=push: an unread arrival is no verdict" 2 "cannot read the head's arrival and labels of #3" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
push_facts
printf 'gh: Server Error (HTTP 502)\n' >"$TMP/fix/rollup.err"
check "ci=push: an unreadable rollup is no verdict" 2 "cannot read the checks of #3" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
printf '{}' >"$TMP/fix/rollup.json"; rm -f "$TMP/fix/rollup.err"
check "ci=push: a rollup that read back without its key is no verdict" 2 "read back without a rollup" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
printf 'not json' >"$TMP/fix/rollup.json"
push_facts "$AT_HEAD" --arg p .github/workflows/ci.yml --arg k SUCCESS
check "ci=push: an unparseable rollup is no verdict (exit 2)" 2 "read back unparseable" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rollup '[]'
: >"$TMP/fix/calls"
run_gate --repo o/r --pr 3 --sender maint-bot --head H0 >/dev/null
check "a stale --head reads no CI at all" 1 "" grep -n "statusCheckRollup" "$TMP/fix/calls"

conf "maintainer=maint-bot" "maintainer_merge=squash" "ci=ready"
GREEN_SUITES='{"data":{"repository":{"workflows":{"entries":[{"path":".github/workflows/ci.yml","object":{"text":"# category: test\non:\n  pull_request:\n"}}]},"pullRequest":{"headRefOid":"H1","createdAt":"2026-12-10T08:00:00Z","timelineItems":{"nodes":[{"createdAt":"2026-12-10T10:00:00Z"}]},"commits":{"nodes":[{"commit":{"oid":"H1","checkSuites":{"totalCount":1,"nodes":[{"status":"COMPLETED","conclusion":"SUCCESS","createdAt":"2026-12-10T10:00:05Z","app":{"slug":"github-actions"},"workflowRun":{"file":{"path":".github/workflows/ci.yml"},"workflow":{"name":"CI","resourcePath":"/o/r/actions/workflows/ci.yml"}},"checkRuns":{"totalCount":1,"nodes":[{"status":"COMPLETED","conclusion":"SUCCESS"}]}}]},"status":{"contexts":[]}}}]}}}}}'
rm -f "$TMP/fix/suites.auto"
printf '%s' "$GREEN_SUITES" >"$TMP/fix/suites.json"
check "ci=ready: a head whose CI ran since ready and passed merges" 0 "merge" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
jq -c '.data.repository.pullRequest.commits.nodes[0].commit.checkSuites.nodes[0].checkRuns.nodes[0].conclusion = "FAILURE"' \
  <<<"$GREEN_SUITES" >"$TMP/fix/suites.json"
check "ci=ready: a rerun gone red since the label refuses" 1 "ci=ready grades it red" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
jq -c '.data.repository.pullRequest.commits.nodes[0].commit.status.contexts = [{"state":"FAILURE"}]' \
  <<<"$GREEN_SUITES" >"$TMP/fix/suites.json"
check "ci=ready: a third-party status gone red refuses" 1 "ci=ready grades it red" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
jq -c '.data.repository.pullRequest.commits.nodes[0].commit.checkSuites.nodes[0].checkRuns.nodes[0].conclusion = "SKIPPED"' \
  <<<"$GREEN_SUITES" >"$TMP/fix/suites.json"
check "ci=ready: the draft run's skips refuse" 1 "ci=ready grades it notrun" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
jq -c '.data.repository.workflows.entries = [] | .data.repository.pullRequest.commits.nodes[0].commit.checkSuites = {totalCount: 0, nodes: []}' \
  <<<"$GREEN_SUITES" >"$TMP/fix/suites.json"
check "ci=ready: no CI inside the grace refuses" 1 "ci=ready grades it pending" \
  env NOW_EPOCH="$(date -u -d 2026-12-10T10:05:00Z +%s)" PATH="$TMP/bin:$PATH" GH_FIX="$TMP/fix" LABELS_CONF="$TMP/labels.conf" \
  bash "$CMD" --repo o/r --pr 3 --sender maint-bot --head H1
check "ci=ready: no CI after the grace merges, as the sweep does" 0 "merge" \
  env NOW_EPOCH="$(date -u -d 2026-12-10T10:20:00Z +%s)" PATH="$TMP/bin:$PATH" GH_FIX="$TMP/fix" LABELS_CONF="$TMP/labels.conf" \
  bash "$CMD" --repo o/r --pr 3 --sender maint-bot --head H1
jq -c '.data.repository.pullRequest.commits.nodes[0].commit.checkSuites = {totalCount: 0, nodes: []}' \
  <<<"$GREEN_SUITES" >"$TMP/fix/suites.json"
check "ci=ready: a covered workflow that never reported refuses, even after the grace" 1 "ci=ready grades it missing-late" \
  env NOW_EPOCH="$(date -u -d 2026-12-11T10:00:00Z +%s)" PATH="$TMP/bin:$PATH" GH_FIX="$TMP/fix" LABELS_CONF="$TMP/labels.conf" \
  bash "$CMD" --repo o/r --pr 3 --sender maint-bot --head H1
jq -c '.data.repository.workflows.entries += [{path: ".github/workflows/e2e.yml", object: {text: "# category: test\non:\n  pull_request:\n    types: [ready_for_review]\n"}}]
  | .data.repository.pullRequest.labels = {nodes: [{name: "ci:waived"}]}
  | .data.repository.pullRequest.waivers = {nodes: [{createdAt: "2026-12-10T11:00:00Z", actor: {__typename: "User", login: $who}, label: {name: "ci:waived"}}]}' \
  --arg who maint-bot <<<"$GREEN_SUITES" >"$TMP/fix/suites.json"
check "ci=ready: the maintainer's ci:waived lets a missing workflow through, with a warning" 0 "a maintainer's ci:waived lets it through" \
  at_merged 2026-12-11T10:00:00Z
jq -c '.data.repository.pullRequest.waivers.nodes[0].actor.login = "builder-bot"' <"$TMP/fix/suites.json" >"$TMP/fix/s2" && mv "$TMP/fix/s2" "$TMP/fix/suites.json"
check "...but not anyone else's" 1 "ci=ready grades it missing-late" \
  env NOW_EPOCH="$(date -u -d 2026-12-11T10:00:00Z +%s)" PATH="$TMP/bin:$PATH" GH_FIX="$TMP/fix" LABELS_CONF="$TMP/labels.conf" \
  bash "$CMD" --repo o/r --pr 3 --sender maint-bot --head H1
printf 'gh: Server Error (HTTP 502)\n' >"$TMP/fix/suites.err"
check "ci=ready: unreadable suites are no verdict" 2 "cannot read the check suites of #3" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
rm -f "$TMP/fix/suites.err"
conf "maintainer=maint-bot" "maintainer_merge=squash" "ci=bogus"
check "a malformed ci= line is no verdict" 2 "cannot read the ci= setting" run_gate --repo o/r --pr 3 --sender maint-bot --head H1

printf '\nmerge-gate: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
