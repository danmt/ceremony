#!/usr/bin/env bash
# shellcheck disable=SC2016 # the bash -c and awk programs expand in the child, not here
# driver= and planning= in labels.conf (#652), and the single-driver guard:
# exactly one driver sweeps a repository. lib/driver.sh decides; the rows
# below pin the decision and every workflow step that obeys it. set -u, not
# -e: failures are behaviour for the harness to read.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
. "$ROOT/test/harness.sh"
# shellcheck source=lib/driver.sh
. "$ROOT/lib/driver.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

conf() { # $1 = name, rest = lines
  local f="$TMP/$1.conf"
  shift
  printf '%s\n' 'panel=a b' 'triage-actors=t' "$@" >"$f"
  printf '%s\n' "$f"
}

# ---- the readers ---------------------------------------------------------------
check "no driver line means actions" 0 "actions" conf_driver "$(conf none)"
check "driver=crew is read" 0 "crew" conf_driver "$(conf crew driver=crew)"
check "driver=actions is read" 0 "actions" conf_driver "$(conf actions driver=actions)"
check "an unknown driver is refused, naming the line" 2 "driver=jenkins" conf_driver "$(conf bad driver=jenkins)"
check "an empty driver is refused" 2 "is not one of: crew actions" conf_driver "$(conf empty driver=)"
check "a second driver line is refused" 2 "duplicate driver= line" conf_driver "$(conf twice driver=crew driver=actions)"
check "a missing conf is refused" 2 "missing config" conf_driver "$TMP/absent.conf"
check "no planning line means ceremony" 0 "ceremony" conf_planning "$(conf none)"
check "planning=crew is read" 0 "crew" conf_planning "$(conf planned planning=crew)"
check "an unknown planning is refused" 2 "planning=jira" conf_planning "$(conf badplan planning=jira)"
check "a key that only starts the same is not the setting" 0 "actions" conf_driver "$(conf prefix drivers=crew)"
check "no auto_merge line means off" 0 "off" conf_auto_merge "$(conf none)"
check "auto_merge=squash is read" 0 "squash" conf_auto_merge "$(conf am auto_merge=squash)"
check "auto_merge_release=merge is read, apart from auto_merge" 0 "merge" \
  conf_auto_merge_release "$(conf amr auto_merge=squash auto_merge_release=merge)"
check "auto_merge_release= is not read as auto_merge=" 0 "off" conf_auto_merge "$(conf amr2 auto_merge_release=merge)"
check "auto_merge outside its closed set is refused" 2 "auto_merge=yes" conf_auto_merge "$(conf ambad auto_merge=yes)"

# ---- the gate --------------------------------------------------------------------
check "driver=actions: the sweep runs on a schedule" 0 "yes" driver_gate sweep actions schedule github-actions
check "driver=actions: the sweep runs on a bot dispatch" 0 "yes" driver_gate sweep actions workflow_dispatch "github-actions[bot]"
check "driver=actions: the rerun service runs" 0 "yes" driver_gate rerun actions pull_request_target builder
check "driver=crew: a scheduled sweep stands down" 0 "no" driver_gate sweep crew schedule github-actions
check "driver=crew: a bot's dispatch (the old trigger job) stands down" 0 "no" driver_gate sweep crew workflow_dispatch "github-actions[bot]"
check "driver=crew: an App's dispatch stands down" 0 "no" driver_gate sweep crew workflow_dispatch "crew-engine[bot]"
check "driver=crew: a person's dispatch sweeps — the hand fallback" 0 "yes" driver_gate sweep crew workflow_dispatch danmt
check "driver=crew: a dispatch with no actor stands down" 0 "no" driver_gate sweep crew workflow_dispatch ""
check "driver=crew: the rerun service always stands down" 0 "no" driver_gate rerun crew pull_request_target builder
check "an unknown role is refused" 2 "unknown gate role" driver_gate scope crew push x

# ---- the workflow step -----------------------------------------------------------
gate() { # $1 = conf, $2 = role, $3 = event, $4 = actor → stdout + the output file
  : >"$TMP/out"
  LABELS_CONF="$1" GITHUB_EVENT_NAME="$3" GITHUB_ACTOR="$4" GITHUB_OUTPUT="$TMP/out" \
    bash "$ROOT/lib/driver.sh" gate "$2" && cat "$TMP/out"
}
check "the step writes run=no and says why under driver=crew" 0 "run=no" gate "$(conf crew driver=crew)" sweep schedule github-actions
check "...naming the hand fallback" 0 "Dispatch it by hand, or set driver=actions" gate "$(conf crew driver=crew)" sweep schedule github-actions
check "the step writes run=yes under driver=actions" 0 "run=yes" gate "$(conf actions driver=actions)" sweep schedule github-actions
check "the step writes run=yes with no driver line" 0 "run=yes" gate "$(conf none)" sweep schedule github-actions
check "a malformed driver fails the step — red is the alarm" 2 "driver=both" gate "$(conf both driver=both)" sweep schedule github-actions
check "the step without a role is a usage error" 2 "usage" bash "$ROOT/lib/driver.sh" gate

# ---- every step that writes obeys the gate ---------------------------------------
# step_ifs FILE JOB → each step's `if:` inside JOB, one per line, in order, with
# the step's name or uses: beside it.
steps_of() { # $1 = file, $2 = job
  awk -v job="^  $2:\$" '
    $0 ~ job { on = 1; next }
    on && /^  [a-z]/ { exit }
    on && /^      - / { if (step != "") print step "\t" cond; step = $0; cond = ""; next }
    on && /^        if:/ { cond = $0; next }
    on && /^        uses:/ { step = step " " $0; next }
    END { if (step != "") print step "\t" cond }
  ' "$1"
}
SWEEP="$ROOT/.github/workflows/labels-sweep.yml"
RERUN="$ROOT/.github/workflows/ci-rerun.yml"
for job in bootstrap reconcile; do
  check "labels-sweep $job: the gate step asks for the sweep role" 0 'lib/driver.sh" gate sweep' \
    bash -c 'awk -v job="^  $2:\$" "\$0 ~ job { on = 1; next } on && /^  [a-z]/ { exit } on" "$1"' _ "$SWEEP" "$job"
  ungated="$(steps_of "$SWEEP" "$job" | grep -E 'uses: \./(\.ceremony-src/)?actions/' | grep -vF "steps.driver.outputs.run == 'yes'" || true)"
  check "labels-sweep $job: every ceremony action step waits on the gate" 0 "" test -z "$ungated"
  gated="$(steps_of "$SWEEP" "$job" | grep -cF "steps.driver.outputs.run == 'yes'")"
  want=2
  [ "$job" = bootstrap ] || want=4
  check "labels-sweep $job: the gated steps are the $want ceremony action steps — the row above is not vacuous" 0 "" test "$gated" -eq "$want"
  gate_line="$(steps_of "$SWEEP" "$job" | grep -nF 'driver gate' | cut -d: -f1)"
  first_action="$(steps_of "$SWEEP" "$job" | grep -nF 'actions/labels-reconcile' | head -n 1 | cut -d: -f1)"
  check "labels-sweep $job: the gate runs before the first write" 0 "" test "${gate_line:-99}" -lt "${first_action:-0}"
done
check "ci-rerun: the gate step asks for the rerun role" 0 'lib/driver.sh" gate rerun' cat "$RERUN"
ungated="$(steps_of "$RERUN" service | grep -F 'actions/ci-rerun' | grep -vF "steps.driver.outputs.run == 'yes'" || true)"
check "ci-rerun: both service steps wait on the gate" 0 "" test -z "$ungated"
check "the gate's ceremony path covers the dogfood and the pinned checkout" 0 \
  "github.repository == 'heavy-duty/ceremony' && '.' || '.ceremony-src'" cat "$SWEEP"

# ---- the driver=crew caller the guide publishes ------------------------------------
GUIDE="$ROOT/docs/CONSUMERS.md"
crew_stub() {
  awk '/^The complete housekeeping caller for a `driver=crew` repository:$/ { armed = 1; next }
       armed && /^```yaml$/ { inblock = 1; next }
       inblock && /^```$/ { exit }
       inblock' "$GUIDE"
}
crew_stub >"$TMP/crew-stub.yml"
check "the guide publishes the driver=crew caller" 0 "name: housekeeping" cat "$TMP/crew-stub.yml"
check "...its first line is its category" 0 "# category: housekeeping" head -n 1 "$TMP/crew-stub.yml"
bare() { grep -vE '^[[:space:]]*#' "$1" | sed 's/[[:space:]]#.*$//'; }
triggers() { bare "$1" | awk '/^on:/ { on = 1; next } on && /^[^ ]/ { exit } on && /^  [a-z_]+:/ { sub(/^  /, ""); sub(/:.*/, ""); print }' | tr '\n' ' '; }
check "...keeps only a hand dispatch: no PR, issue or schedule trigger" 0 "workflow_dispatch " triggers "$TMP/crew-stub.yml"
check "...keeps the bootstrap input the sweep's bootstrap job reads" 0 "bootstrap:" cat "$TMP/crew-stub.yml"
check "...has the one sweep job" 0 "sweep " bash -c 'awk "/^jobs:/ { on = 1; next } on && /^  [a-z][a-z-]*:\$/ { sub(/:\$/, \"\"); sub(/^  /, \"\"); print }" "$1" | tr "\n" " "' _ "$TMP/crew-stub.yml"
check_absent "...passes no release_workflow" 0 "release_workflow" bare "$TMP/crew-stub.yml"
check_absent "...passes no post_merge_workflow" 0 "post_merge_workflow" bare "$TMP/crew-stub.yml"
check "...and the guide gives the refs guard a CI job" 0 "if: github.event_name == 'pull_request'" \
  bash -c 'awk "/^\\*\\*The refs guard moves into CI\\.\\*\\*/ { on = 1 } on" "$1" | head -n 20' _ "$GUIDE"
if command -v actionlint >/dev/null 2>&1; then
  mkdir -p "$TMP/lint/.github/workflows"
  sed 's/@<pinned-tag>/@0.8.0/' "$TMP/crew-stub.yml" >"$TMP/lint/.github/workflows/housekeeping.yml"
  check "the driver=crew caller at a tag passes actionlint" 0 "" \
    bash -c 'cd "$1" && actionlint .github/workflows/housekeeping.yml' _ "$TMP/lint"
elif [ -n "${CEREMONY_REQUIRE_ACTIONLINT:-}" ]; then
  echo "FAIL: CEREMONY_REQUIRE_ACTIONLINT is set but actionlint is missing"
  FAIL=$((FAIL + 1))
fi

summary
