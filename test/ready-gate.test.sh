#!/usr/bin/env bash
# shellcheck disable=SC2016 # the bash -c programs expand in the child, not here
# CI on ready (#645): which pull request goes back to draft, and when.
# lib/ready-gate.sh decides; actions/ready-gate/run.sh gathers the facts and
# makes the one write; labels-reconcile drafts at round close. set -u, not
# -e: failures are behaviour for the harness to read.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
. "$ROOT/test/harness.sh"
# shellcheck source=lib/ready-gate.sh
. "$ROOT/lib/ready-gate.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

conf() { # $1 = name, rest = lines
  local f="$TMP/$1.conf"
  shift
  printf '%s\n' 'panel=a b' 'triage-actors=t' "$@" >"$f"
  printf '%s\n' "$f"
}

# ---- the setting ---------------------------------------------------------------
check "no ci line means push" 0 "push" conf_ci "$(conf none)"
check "ci=ready is read" 0 "ready" conf_ci "$(conf ready ci=ready)"
check "ci=push is read" 0 "push" conf_ci "$(conf push ci=push)"
check "an unknown ci value is refused, naming the line" 2 "ci=draft" conf_ci "$(conf bad ci=draft)"
check "an empty ci value is refused" 2 "is not one of: ready push" conf_ci "$(conf empty ci=)"
check "a second ci line is refused" 2 "duplicate ci= line" conf_ci "$(conf twice ci=ready ci=push)"
check "a missing conf is refused" 2 "missing config" conf_ci "$TMP/absent.conf"
check "a key that only starts the same is not the setting" 0 "push" conf_ci "$(conf prefix cis=ready)"
# shellcheck source=lib/settings.sh
. "$ROOT/lib/settings.sh"
check "ci= is a setting line, never a label row" 0 "" conf_setting_line "ci=ready"

# ---- a push to a pull request --------------------------------------------------
push() { # KEY=VALUE... → the decision, from a ready PR whose head is the event's
  env CI_MODE=ready PR_STATE=OPEN PR_DRAFT=false PR_HEAD=h1 EVENT_HEAD=h1 \
    PUSHED_AT=1000 READY_AT=900 "$@" bash "$ROOT/lib/ready-gate.sh" decide push
}
check "a push to a ready head converts" 0 "convert" push
check "...with no ready moment at all (opened ready) too" 0 "convert" push READY_AT=
check "...and with the push's time unread, too: unknown order converts" 0 "convert" push PUSHED_AT=
check "a ready moment in the push's own second converts" 0 "convert" push READY_AT=1000
check "a ready moment after the push keeps it: CI ran on that head" 0 "keep: marked ready after this push" push READY_AT=1001
check "a draft is a no-op" 0 "keep: already a draft" push PR_DRAFT=true
check "a moved head is the later push's to decide" 0 "keep: the head moved on to h2" push PR_HEAD=h2
check "a closed pull request is left" 0 "keep: the pull request is CLOSED" push PR_STATE=CLOSED
check "ci=push converts nothing" 0 "keep: ci=push" push CI_MODE=push
check "a missing fact refuses" 2 "EVENT_HEAD is empty" push EVENT_HEAD=
check "a draft flag the read lost refuses rather than converts" 2 "PR_DRAFT is empty" push PR_DRAFT=
check "a malformed time refuses" 2 "not epoch seconds" push PUSHED_AT=yesterday

# ---- a red run ----------------------------------------------------------------
red() {
  env CI_MODE=ready RUN_EVENT=pull_request RUN_CONCLUSION=failure RUN_HEAD=h1 RUN_STARTED_AT=1000 \
    PR_NUMBER=7 PR_DRAFT=false PR_HEAD=h1 READY_AT=900 "$@" bash "$ROOT/lib/ready-gate.sh" decide red
}
check "a failed run on the ready head converts" 0 "convert" red
check "...a timed-out one too" 0 "convert" red RUN_CONCLUSION=timed_out
check "...and one that never started" 0 "convert" red RUN_CONCLUSION=startup_failure
check "a cancelled run keeps it: the newer ready moment's run is the verdict" 0 "keep: the run concluded cancelled" red RUN_CONCLUSION=cancelled
check "a green run keeps it" 0 "keep: the run concluded success" red RUN_CONCLUSION=success
check "a run waiting on approval keeps it" 0 "keep: the run concluded action_required" red RUN_CONCLUSION=action_required
check "a push run belongs to no pull request" 0 "keep: a push run" red RUN_EVENT=push
check "no open pull request at the head keeps" 0 "keep: no open pull request" red PR_NUMBER=
check "a draft is a no-op" 0 "keep: already a draft" red PR_DRAFT=true
check "a run on a superseded head keeps" 0 "keep: the head moved on to h2" red PR_HEAD=h2
check "a run that started before the newest ready moment keeps" 0 "keep: this run started before" red READY_AT=1001
check "a run started in the ready moment's own second converts" 0 "convert" red READY_AT=1000
check "ci=push converts nothing" 0 "keep: ci=push" red CI_MODE=push
check "a missing conclusion refuses" 2 "RUN_CONCLUSION is empty" red RUN_CONCLUSION=
check "an unknown mode is refused" 2 "usage:" bash "$ROOT/lib/ready-gate.sh" decide merge

# ---- the action: facts in, one write out ---------------------------------------
# A gh stub that serves fixtures and records every call; the mutation is the
# only write.
mkdir -p "$TMP/stub"
cat >"$TMP/stub/gh" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_RECORD"
case "$*" in
  *contents/.github/labels.conf*) cat "$GH_CONF" ;;
  *convertPullRequestToDraft*)
    [ "${GH_CONVERT_FAIL:-}" = 1 ] && { echo "Resource not accessible by integration" >&2; exit 1; }
    printf '{"data":{"convertPullRequestToDraft":{"pullRequest":{"isDraft":%s}}}}\n' "${GH_CONVERT_ANSWER:-true}" ;;
  *"actions/runs/"*) printf '%s\n' "${GH_RUN_CREATED-2026-12-10T10:00:00Z}" ;;
  *"issues/7/comments?per_page"*) printf '%s\n' "${GH_COMMENTS:-}" ;;
  *"issues/7/comments"*) echo '{}' ;;
  *"workflow run"*) [ "${GH_DISPATCH_FAIL:-}" = 1 ] && exit 1; echo ok ;;
  *ReadyForReviewEvent*) cat "$GH_PR" ;;
  *"/commits/"*"/pulls"*) printf '%s\n' "${GH_COMMIT_PULLS:-}" ;;
  *"repos/o/r/pulls"*) printf '%s\n' "${GH_HEAD_PULLS:-}" ;;
  *) echo "unexpected gh call: $*" >&2; exit 1 ;;
esac
EOF
chmod +x "$TMP/stub/gh"

pr_json() { # $1 = isDraft, $2 = head, $3 = ready time or empty
  local nodes='[]'
  [ -z "$3" ] || nodes="[{\"createdAt\": \"$3\"}]"
  printf '{"data":{"repository":{"pullRequest":{"id":"PR_node","state":"OPEN","isDraft":%s,"headRefOid":"%s","timelineItems":{"nodes":%s}}}}}\n' "$1" "$2" "$nodes"
}

gate() { # $1 = event name, $2 = payload file, $3 = conf, $4 = PR fixture; rest = env
  local event="$1" payload="$2" c="$3" pr="$4"
  shift 4
  : >"$TMP/record"
  env PATH="$TMP/stub:$PATH" GH_RECORD="$TMP/record" GH_CONF="$c" GH_PR="$pr" \
    GITHUB_REPOSITORY=o/r GITHUB_EVENT_NAME="$event" GITHUB_EVENT_PATH="$payload" GITHUB_RUN_ID=55 "$@" \
    bash "$ROOT/actions/ready-gate/run.sh"
}
converted() { grep -c convertPullRequestToDraft "$TMP/record"; }

READY_CONF="$(conf gready ci=ready)"
PUSH_CONF="$(conf gpush)"
cat >"$TMP/sync.json" <<'EOF'
{"action":"synchronize","repository":{"default_branch":"main"},
 "pull_request":{"number":7,"head":{"sha":"h1"},"updated_at":"2026-12-10T10:00:00Z","draft":false}}
EOF
sed 's/2026-12-10T10:00:00Z/2026-12-10T11:00:00Z/' "$TMP/sync.json" >"$TMP/sync-edited.json"
pr_json false h1 "2026-12-10T09:00:00Z" >"$TMP/pr-ready.json"
pr_json true h1 "2026-12-10T09:00:00Z" >"$TMP/pr-draft.json"
pr_json false h1 "2026-12-10T10:00:05Z" >"$TMP/pr-reready.json"

check "a push to a ready pull request converts it" 0 "#7: converted to draft — a push landed on the ready head h1" \
  gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-ready.json"
check "...with exactly one write" 0 "1" converted
check "...against the pull request's node id" 0 "id=PR_node" grep -F "id=PR_node" "$TMP/record"
check "...and labels.conf read from the default branch" 0 "contents/.github/labels.conf?ref=main" cat "$TMP/record"
check "a push to a draft writes nothing" 0 "#7: keep: already a draft" \
  gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-draft.json"
check "...not one conversion" 1 "0" converted
check "a push the builder marked ready after writes nothing" 0 "keep: marked ready after this push" \
  gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-reready.json"
check "under ci=push the conf is the only read" 0 "keep: ci=push" \
  gate pull_request_target "$TMP/sync.json" "$PUSH_CONF" "$TMP/pr-ready.json"
check "...one call in all" 0 "1" bash -c 'wc -l <"$1" | tr -d " "' _ "$TMP/record"
check "DRY_RUN narrates the conversion" 0 "DRY_RUN: would convert to draft" \
  gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-ready.json" DRY_RUN=1
check "...and makes none" 1 "0" converted
check "the push's time is this run's creation, never the payload's updated_at" 0 "repos/o/r/actions/runs/55" cat "$TMP/record"
check "...so an edit after the push (updated_at moved past the ready moment) still converts" 0 "converted to draft" \
  gate pull_request_target "$TMP/sync-edited.json" "$READY_CONF" "$TMP/pr-ready.json"
check "...and an unread run time converts: unknown order" 0 "converted to draft" \
  gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-reready.json" GH_RUN_CREATED=
check "a ReopenedEvent is a ready moment too" 0 "ReopenedEvent" cat "$TMP/record"
check "a refused conversion is a red job" 1 "could not convert to draft" \
  gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-ready.json" GH_CONVERT_FAIL=1
check "...that comments on the pull request, naming the head" 0 "ready-gate:refused:h1" cat "$TMP/record"
check "...with the API's reason" 0 "Resource not accessible by integration" cat "$TMP/record"
check "...posting it" 0 "1" bash -c 'grep -c "issues/7/comments -f" "$1"' _ "$TMP/record"
check "...after looking for its marker through every page" 0 "api --paginate repos/o/r/issues/7/comments?per_page=100" cat "$TMP/record"
gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-ready.json" GH_CONVERT_FAIL=1 \
  GH_COMMENTS='<!-- ready-gate:refused:h1 -->' >/dev/null 2>&1
check "...the second refusal at that head posts no second comment" 0 "0" \
  bash -c 'grep -c "issues/7/comments -f" "$1" || true' _ "$TMP/record"
check "an answer that is not a draft is a refusal too, never a silent success" 1 "is not a draft" \
  gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-ready.json" GH_CONVERT_ANSWER=false
gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-ready.json" SWEEP_WORKFLOW=housekeeping.yml >/dev/null
check "a conversion dispatches the sweep when asked, so the labels follow at once" 0 "workflow run housekeeping.yml -R o/r -f bootstrap=no" \
  cat "$TMP/record"
check "...and a failed dispatch only warns: the conversion stands" 0 "could not dispatch housekeeping.yml" \
  gate pull_request_target "$TMP/sync.json" "$READY_CONF" "$TMP/pr-ready.json" SWEEP_WORKFLOW=housekeeping.yml GH_DISPATCH_FAIL=1
sed 's/"synchronize"/"labeled"/' "$TMP/sync.json" >"$TMP/labeled.json"
check "a non-push PR event is no push" 0 "keep: a labeled event is not a push" \
  gate pull_request_target "$TMP/labeled.json" "$READY_CONF" "$TMP/pr-ready.json"
check "an unreadable conf is a red job" 1 "ci=draft" \
  gate pull_request_target "$TMP/sync.json" "$(conf gbad ci=draft)" "$TMP/pr-ready.json"

# A fork's run names no pull request; the commit's pull requests are asked,
# then the head branch.
run_payload() { # $1 = conclusion, $2 = event, $3 = pull_requests JSON
  printf '{"repository":{"default_branch":"main"},"workflow_run":{"event":"%s","conclusion":"%s","head_sha":"h1","created_at":"2026-12-10T10:00:00Z","run_started_at":"2026-12-10T10:00:00Z","head_branch":"feat/x","head_repository":{"owner":{"login":"forker"}},"pull_requests":%s}}\n' "$2" "$1" "$3"
}
run_payload failure pull_request '[]' >"$TMP/red-fork.json"
check "a red run on a fork's ready head converts it" 0 "#7: converted to draft — the run on the ready head h1 concluded failure" \
  gate workflow_run "$TMP/red-fork.json" "$READY_CONF" "$TMP/pr-ready.json" GH_COMMIT_PULLS=7
check "...found through the commit's pull requests" 0 "repos/o/r/commits/h1/pulls" cat "$TMP/record"
gate workflow_run "$TMP/red-fork.json" "$READY_CONF" "$TMP/pr-ready.json" GH_HEAD_PULLS=7 >/dev/null
check "...falling back to the head branch when that finds none" 0 "head=forker:feat/x" cat "$TMP/record"
check "...and converting what it finds" 0 "1" converted
run_payload failure pull_request '[{"number":7,"head":{"sha":"h1"}}]' >"$TMP/red-same.json"
check "a same-repository run names its pull request" 0 "converted to draft" \
  gate workflow_run "$TMP/red-same.json" "$READY_CONF" "$TMP/pr-ready.json"
check "...with no lookup" 1 "" grep -F "/pulls" "$TMP/record"
check "a red run nobody's pull request heads is left" 0 "keep: no open pull request" \
  gate workflow_run "$TMP/red-fork.json" "$READY_CONF" "$TMP/pr-ready.json"
run_payload success pull_request '[]' >"$TMP/green.json"
check "a green run reads no pull request" 0 "keep: the run concluded success" \
  gate workflow_run "$TMP/green.json" "$READY_CONF" "$TMP/pr-ready.json" GH_COMMIT_PULLS=7
check "...and writes nothing" 1 "0" converted
pr_json false h1 "2026-12-10T10:00:05Z" >"$TMP/pr-later-ready.json"
check "a red run older than the newest ready moment keeps it" 0 "keep: this run started before" \
  gate workflow_run "$TMP/red-fork.json" "$READY_CONF" "$TMP/pr-later-ready.json" GH_COMMIT_PULLS=7
sed 's/"run_started_at":"2026-12-10T10:00:00Z"/"run_started_at":"2026-12-10T11:00:00Z"/; s/"created_at":"2026-12-10T10:00:00Z"/"created_at":"2026-12-10T08:00:00Z"/' \
  "$TMP/red-fork.json" >"$TMP/red-rerun.json"
check "a rerun, now, of a run created before the newest ready moment keeps it" 0 "keep: this run started before" \
  gate workflow_run "$TMP/red-rerun.json" "$READY_CONF" "$TMP/pr-ready.json" GH_COMMIT_PULLS=7
check "a schedule is neither" 0 "keep: a schedule event" \
  gate schedule "$TMP/green.json" "$READY_CONF" "$TMP/pr-ready.json"

# The run never reads the head tree and never interpolates the payload into a
# command: no checkout, no `${{` in the action.
check "the action checks out nothing" 1 "" grep -n "checkout" "$ROOT/actions/ready-gate/action.yml" "$ROOT/actions/ready-gate/run.sh"
check "the action splices no expression into its script" 1 "" \
  grep -n 'github.event' "$ROOT/actions/ready-gate/action.yml"
check "the token is an input, GITHUB_TOKEN by default" 0 "default: \${{ github.token }}" cat "$ROOT/actions/ready-gate/action.yml"
check "...and the step converts with it" 0 "GH_TOKEN: \${{ inputs.token }}" cat "$ROOT/actions/ready-gate/action.yml"

# ---- the round close (labels-reconcile) ----------------------------------------
reconcile() { # runs a probe in a subshell with the reconciler sourced
  (
    # shellcheck source=actions/labels-reconcile/labels-reconcile.sh
    . "$ROOT/actions/labels-reconcile/labels-reconcile.sh"
    printf '%s\n' 'panel=bot1 bot2 author' >"$TMP/rc.conf"
    load_config "$TMP/rc.conf"
    set_required_bots author
    REPO=o/r HEAD_SHA=h2 DRAFT=false REQUESTED="" PR_NODE_ID=PR_node CI_MODE=ready
    : >"$TMP/rc-record"
    RC_EMPTY='{"data":{"repository":{"pullRequest":{"timelineItems":{"nodes":[]},"comments":{"nodes":[]}}}}}'
    # shellcheck disable=SC2317,SC2329 # called by the sourced reconciler
    gh() {
      printf '%s\n' "$*" >>"$TMP/rc-record"
      case "$*" in
        *convertPullRequestToDraft*)
          [ -z "${RC_CONVERT_FAIL:-}" ] || { echo "Resource not accessible by integration"; return 1; }
          echo '{"data":{"convertPullRequestToDraft":{"pullRequest":{"isDraft":true}}}}' ;;
        *ReadyForReviewEvent*) printf '%s\n' "${RC_READY:-$RC_EMPTY}" ;;
        *--paginate*) printf '%s\n' "${RC_OLD_COMMENTS:-}" ;;
      esac
    }
    "$@"
  )
}
rv() { # login state commit submitted_at → one review
  printf '{"user":{"login":"%s"},"state":"%s","commit_id":"%s","submitted_at":"%s"}' "$1" "$2" "$3" "$4"
}
CLOSED_BLOCK="[$(rv bot1 APPROVED h2 2026-12-10T10:00:00Z),$(rv bot2 CHANGES_REQUESTED h2 2026-12-10T10:05:00Z)]"
probe() { # $1 = reviews JSON; rest = KEY=VALUE overrides → whether it converted, and DRAFT after
  local reviews="$1"
  shift
  reconcile bash_probe "$reviews" "$@"
}
bash_probe() {
  local kv
  REVIEWS_JSON="$1"
  shift
  for kv in "$@"; do
    printf -v "${kv%%=*}" '%s' "${kv#*=}"
  done
  reconcile_round_close_draft 7 >/dev/null
  # shellcheck disable=SC2031 # read in the same subshell that set it
  printf 'converted=%s draft=%s\n' "$(grep -c convertPullRequestToDraft "$TMP/rc-record")" "$DRAFT"
}
check "a round closed with a changes-requested verdict at the head converts" 0 "converted=1 draft=true" \
  probe "$CLOSED_BLOCK"
check "...but not before every panelist answered: one still requested" 0 "converted=0 draft=false" \
  probe "$CLOSED_BLOCK" REQUESTED=bot1
check "...nor with one panelist yet to give a verdict" 0 "converted=0 draft=false" \
  probe "[$(rv bot2 CHANGES_REQUESTED h2 2026-12-10T10:05:00Z)]"
check "...nor when a comment is a panelist's only word" 0 "converted=0 draft=false" \
  probe "[$(rv bot1 COMMENTED h2 2026-12-10T10:00:00Z),$(rv bot2 CHANGES_REQUESTED h2 2026-12-10T10:05:00Z)]"
check "a full approval is no round to answer" 0 "converted=0 draft=false" \
  probe "[$(rv bot1 APPROVED h2 2026-12-10T10:00:00Z),$(rv bot2 APPROVED h2 2026-12-10T10:05:00Z)]"
check "a changes-requested verdict on an older head closes no round at this one" 0 "converted=0 draft=false" \
  probe "[$(rv bot1 APPROVED h2 2026-12-10T10:00:00Z),$(rv bot2 CHANGES_REQUESTED h1 2026-12-10T09:05:00Z)]"
check "a ready moment after the round spends the licence" 0 "converted=0 draft=false" \
  probe "$CLOSED_BLOCK" 'RC_READY={"data":{"repository":{"pullRequest":{"timelineItems":{"nodes":[{"createdAt":"2026-12-10T10:06:00Z"}]}}}}}'
check "a ready moment before the round does not" 0 "converted=1 draft=true" \
  probe "$CLOSED_BLOCK" 'RC_READY={"data":{"repository":{"pullRequest":{"timelineItems":{"nodes":[{"createdAt":"2026-12-10T09:00:00Z"}]}}}}}'
check "a draft is a no-op" 0 "converted=0 draft=true" probe "$CLOSED_BLOCK" DRAFT=true
check "ci=push converts nothing" 0 "converted=0 draft=false" probe "$CLOSED_BLOCK" CI_MODE=push
# The builder's round-answered signal (crew's MARK_ANSWERED) spends the licence
# as a ready moment does: strictly after the round's newest verdict, at HEAD.
answered() { # $1 = comment time, $2 = sha named, $3 = author → RC_READY with that comment
  printf 'RC_READY={"data":{"repository":{"pullRequest":{"timelineItems":{"nodes":[]},"comments":{"nodes":[{"author":{"login":"%s"},"body":"📣 round answered at head %s","createdAt":"%s"}]}}}}}' \
    "${3:-author}" "$2" "$1"
}
check "the builder's answered signal after the round spends the licence" 0 "converted=0 draft=false" \
  probe "$CLOSED_BLOCK" AUTHOR=author "$(answered 2026-12-10T10:06:00Z h2)"
check "...but one posted before the round's last verdict does not" 0 "converted=1 draft=true" \
  probe "$CLOSED_BLOCK" AUTHOR=author "$(answered 2026-12-10T10:04:00Z h2)"
check "...nor one in the verdict's own second (order unknown drafts)" 0 "converted=1 draft=true" \
  probe "$CLOSED_BLOCK" AUTHOR=author "$(answered 2026-12-10T10:05:00Z h2)"
check "...nor one naming an older head" 0 "converted=1 draft=true" \
  probe "$CLOSED_BLOCK" AUTHOR=author "$(answered 2026-12-10T10:06:00Z h1)"
check "...nor one someone else posted" 0 "converted=1 draft=true" \
  probe "$CLOSED_BLOCK" AUTHOR=author "$(answered 2026-12-10T10:06:00Z h2 bot1)"
check "a ready moment in the verdict's own second does not spend it" 0 "converted=1 draft=true" \
  probe "$CLOSED_BLOCK" 'RC_READY={"data":{"repository":{"pullRequest":{"timelineItems":{"nodes":[{"createdAt":"2026-12-10T10:05:00Z"}]}}}}}'
check "changes requested, then approved by the same reviewer at the head, closes no unapproved round" 0 "converted=0 draft=false" \
  probe "[$(rv bot1 APPROVED h2 2026-12-10T10:00:00Z),$(rv bot2 CHANGES_REQUESTED h2 2026-12-10T10:05:00Z),$(rv bot2 APPROVED h2 2026-12-10T10:07:00Z)]"
check "approved, then changes requested by the same reviewer, closes it" 0 "converted=1 draft=true" \
  probe "[$(rv bot1 APPROVED h2 2026-12-10T10:00:00Z),$(rv bot2 APPROVED h2 2026-12-10T10:05:00Z),$(rv bot2 CHANGES_REQUESTED h2 2026-12-10T10:07:00Z)]"
check "a dismissed changes-requested verdict is no verdict: no round closes" 0 "converted=0 draft=false" \
  probe "[$(rv bot1 APPROVED h2 2026-12-10T10:00:00Z),$(rv bot2 CHANGES_REQUESTED h2 2026-12-10T10:05:00Z),$(rv bot2 DISMISSED h2 2026-12-10T10:07:00Z)]"
check "a refused conversion leaves it ready" 0 "converted=1 draft=false" probe "$CLOSED_BLOCK" RC_CONVERT_FAIL=1
check "...and comments on the pull request, naming the head" 0 "ready-gate:refused:h2" cat "$TMP/rc-record"
check "...once per head: a marker already there posts nothing" 0 "0" bash -c '
  grep -c "issues/7/comments" "$1" || true' _ "$(probe "$CLOSED_BLOCK" RC_CONVERT_FAIL=1 \
  'RC_READY={"data":{"repository":{"pullRequest":{"timelineItems":{"nodes":[]},"comments":{"nodes":[{"author":{"login":"x"},"body":"<!-- ready-gate:refused:h2 -->","createdAt":"2026-12-10T10:06:00Z"}]}}}}}' >/dev/null; echo "$TMP/rc-record")"
check "...nor when the marker sits on an older page than the newest hundred" 0 "0" bash -c '
  grep -c "issues/7/comments -f" "$1" || true' _ "$(probe "$CLOSED_BLOCK" RC_CONVERT_FAIL=1 \
  'RC_OLD_COMMENTS=<!-- ready-gate:refused:h2 -->' >/dev/null; echo "$TMP/rc-record")"
check "...and posts when no page has it" 0 "1" bash -c '
  grep -c "issues/7/comments -f" "$1" || true' _ "$(probe "$CLOSED_BLOCK" RC_CONVERT_FAIL=1 >/dev/null; echo "$TMP/rc-record")"

# ---- the merge gate under ci=ready (lib/ready-ci.sh) ----------------------------
# shellcheck source=lib/ready-ci.sh
. "$ROOT/lib/ready-ci.sh"
# suite FILE STATUS CREATED CONCLUSION RUN... — one check suite; FILE "" is a
# third-party app's suite, CONCLUSION "-" is none yet, a RUN "-" is running.
suite() {
  local file="$1" st="$2" at="$3" sc="$4" runs="" c wr=null
  shift 4
  for c in "$@"; do
    if [ "$c" = - ]; then runs+='{"status":"IN_PROGRESS","conclusion":null},'
    else runs+="{\"status\":\"COMPLETED\",\"conclusion\":\"$c\"},"; fi
  done
  runs="[${runs%,}]"
  [ -z "$file" ] || wr="{\"file\":{\"path\":\"$file\"},\"workflow\":{\"name\":\"CI\",\"resourcePath\":\"/o/r/actions/workflows/${file##*/}\"}}"
  [ "$sc" = - ] && sc=null || sc="\"$sc\""
  printf '{"status":"%s","conclusion":%s,"createdAt":"%s","app":{"slug":"github-actions"},"workflowRun":%s,"checkRuns":{"totalCount":%s,"nodes":%s}}' \
    "$st" "$sc" "$at" "$wr" "$(jq length <<<"$runs")" "$runs"
}
wf_entry() { # path text → one tree entry
  jq -cn --arg p "$1" --arg t "$2" '{path: $p, object: {text: $t}}'
}
CI_YML=$'# category: test\nname: CI\non:\n  pull_request:\n    types: [opened, reopened, ready_for_review]\n  push:\n    branches: [main]\n'
E2E_YML=$'# category: test\nname: CI\non: [pull_request]\n'
HK_YML=$'# category: housekeeping\nname: housekeeping\non:\n  pull_request_target:\n  workflow_run:\n'
REL_YML=$'# category: release\non:\n  pull_request:\n'
CALL_YML=$'# category: test\non:\n  workflow_call:\n# pull_request: commented out\nif: github.event_name == \'pull_request\'\n'
BASE_ONE="[$(wf_entry .github/workflows/ci.yml "$CI_YML"),$(wf_entry .github/workflows/housekeeping.yml "$HK_YML"),$(wf_entry .github/workflows/release.yml "$REL_YML"),$(wf_entry .github/workflows/release-exercise.yml "$CALL_YML")]"
BASE_TWO="[$(wf_entry .github/workflows/ci.yml "$CI_YML"),$(wf_entry .github/workflows/e2e.yml "$E2E_YML")]"
BASE_NONE="[$(wf_entry .github/workflows/housekeeping.yml "$HK_YML")]"
# head_payload SUITES [CONTEXTS] [READY] [BASE] [TOTAL]
head_payload() {
  local ready="${3-2026-12-10T10:00:00Z}" nodes='[]' base="${4:-$BASE_ONE}" wfs
  [ -z "$ready" ] || nodes="[{\"createdAt\":\"$ready\"}]"
  case "$base" in
    unread) wfs='{}' ;;  # a tree that answered without its entries
    nodir) wfs=null ;;   # GraphQL's answer for a path that does not exist
    *) wfs="{\"entries\":$base}" ;;
  esac
  printf '{"data":{"repository":{"workflows":%s,"pullRequest":{"headRefOid":"h1","createdAt":"2026-12-10T08:00:00Z","timelineItems":{"nodes":%s},"commits":{"nodes":[{"commit":{"oid":"h1","checkSuites":{"totalCount":%s,"nodes":%s},"status":{"contexts":%s}}}]}}}}}' \
    "$wfs" "$nodes" "${5:-$(jq length <<<"$1")}" "$1" "${2:-[]}"
}
grade() { ready_ci_grade h1 <<<"$(head_payload "$@")"; }
T0=2026-12-10T10:00:05Z  # after the ready moment
OLD=2026-12-10T09:00:00Z # before it
CI=.github/workflows/ci.yml
E2E=.github/workflows/e2e.yml
HK="$(suite .github/workflows/housekeeping.yml COMPLETED $T0 SUCCESS SUCCESS SUCCESS)"
check "a ready head whose CI passed is green" 0 "green" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS SKIPPED)]"
check "the draft run's skips beside a green housekeeping run are not green: not run" 0 "notrun" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SKIPPED SKIPPED),$HK]"
check "...nor are skips and neutrals" 0 "notrun" grade "[$(suite $CI COMPLETED $T0 SUCCESS SKIPPED NEUTRAL)]"
check "housekeeping alone, with CI on the default branch, is missing CI, never none" 0 "missing" grade "[$HK]"
check "nothing reported, with CI on the default branch, is missing" 0 "missing" grade "[]"
check "a default branch with no PR CI and nothing reported is none" 0 "none" grade "[$HK]" "" 2026-12-10T10:00:00Z "$BASE_NONE"
check "an unreadable default branch holds" 0 "pending" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z unread
check "...unless something is already red" 0 "red" grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE)]" "" 2026-12-10T10:00:00Z unread
check "a suite still in progress holds" 0 "pending" grade "[$(suite $CI IN_PROGRESS $T0 - SUCCESS)]"
check "...as does a running check" 0 "pending" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS -)]"
check "a queued suite with no runs yet holds" 0 "pending" grade "[$(suite $CI QUEUED $T0 -)]"
check "...beside a green third-party status too" 0 "pending" grade "[$(suite $CI QUEUED $T0 -)]" '[{"state":"SUCCESS"}]'
check "...and beside another green workflow" 0 "pending" grade "[$(suite $CI QUEUED $T0 -),$(suite $E2E COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$BASE_TWO"
check "a suite that failed to start (no runs) is red" 0 "red" grade "[$(suite $CI COMPLETED $T0 STARTUP_FAILURE)]"
check "a suite concluded FAILURE with no runs is red" 0 "red" grade "[$(suite $CI COMPLETED $T0 FAILURE)]"
check "a suite waiting on approval (ACTION_REQUIRED) holds" 0 "pending" grade "[$(suite $CI COMPLETED $T0 ACTION_REQUIRED)]"
check "a stale suite holds" 0 "pending" grade "[$(suite $CI COMPLETED $T0 STALE)]"
check "a run waiting on approval holds" 0 "pending" grade "[$(suite $CI COMPLETED $T0 - ACTION_REQUIRED)]"
check "a run that failed to start is red" 0 "red" grade "[$(suite $CI COMPLETED $T0 - STARTUP_FAILURE)]"
check "a completed suite with no runs and no conclusion holds" 0 "pending" grade "[$(suite $CI COMPLETED $T0 -)]"
check "an expected status holds" 0 "pending" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" '[{"state":"EXPECTED"}]'
check "a pending status holds" 0 "pending" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" '[{"state":"PENDING"}]'
check "an errored status is red" 0 "red" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" '[{"state":"ERROR"}]'
check "a failed status is red" 0 "red" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" '[{"state":"FAILURE"}]'
check "a failed run is red" 0 "red" grade "[$(suite $CI COMPLETED $T0 FAILURE SUCCESS FAILURE)]"
check "a cancelled run is red, never a pass" 0 "red" grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED)]"
check "red outranks pending" 0 "red" grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE),$(suite $E2E IN_PROGRESS $T0 - - -)]" "" 2026-12-10T10:00:00Z "$BASE_TWO"
check "red outranks not run" 0 "red" grade "[$(suite $CI COMPLETED $T0 SUCCESS SKIPPED),$(suite $E2E COMPLETED $T0 FAILURE FAILURE)]" "" 2026-12-10T10:00:00Z "$BASE_TWO"
check "not run outranks green" 0 "notrun" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite $E2E COMPLETED $T0 SUCCESS SKIPPED)]" "" 2026-12-10T10:00:00Z "$BASE_TWO"
check "missing outranks green: a covered workflow that did not report holds" 0 "missing" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$BASE_TWO"
check "a workflow's newest suite is its word" 0 "green" \
  grade "[$(suite $CI COMPLETED 2026-12-10T10:00:01Z FAILURE FAILURE),$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]"
check "...and a newer all-skipped suite is not run, whatever passed before" 0 "notrun" \
  grade "[$(suite $CI COMPLETED 2026-12-10T10:00:01Z SUCCESS SUCCESS),$(suite $CI COMPLETED $T0 SUCCESS SKIPPED)]"
check "a same-second tie of one workflow: red wins, red listed first" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE),$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]"
check "...and red listed last" 0 "red" grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite $CI COMPLETED $T0 FAILURE FAILURE)]"
check "...and red over all-skipped" 0 "red" grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE),$(suite $CI COMPLETED $T0 SUCCESS SKIPPED)]"
check "two files with one name: an older red in one is not hidden by the other" 0 "red" \
  grade "[$(suite $E2E COMPLETED 2026-12-10T10:00:04Z FAILURE FAILURE),$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$BASE_TWO"
check "a covered workflow named like the housekeeping caller still counts, by file" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE | jq -c '.workflowRun.workflow.name = "housekeeping"'),$HK]"
check "the file is read from resourcePath when the run names none" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | jq -c '.workflowRun.file = null')]"
check "the housekeeping caller (by its category, by file) is never CI, red or not" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite .github/workflows/housekeeping.yml COMPLETED $T0 STARTUP_FAILURE)]"
check "a red workflow that is not covered (release) still reddens" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite .github/workflows/release.yml COMPLETED $T0 FAILURE FAILURE)]"
check "...as does a pending one" 0 "pending" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite .github/workflows/release.yml IN_PROGRESS $T0 - -)]"
check "...but its skips or its green say nothing" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite .github/workflows/release.yml COMPLETED $T0 SUCCESS SKIPPED),$(suite .github/workflows/x.yml COMPLETED $T0 SUCCESS SUCCESS)]"
check "re-ready at the same head: an older ready moment's green suite does not count" 0 "pending" \
  grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS),$(suite $CI QUEUED $T0 -)]"
check "...nor alone: the new ready moment has not reported" 0 "missing" grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]"
check "...an older red does not count either" 0 "green" \
  grade "[$(suite $CI COMPLETED $OLD FAILURE FAILURE),$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]"
check "opened ready (no ready event): every suite at the head counts" 0 "green" \
  grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]" "" ""
check "an empty third-party placeholder suite is no evidence" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite "" QUEUED $T0 -)]"
check "a third-party app's red suite counts" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite "" COMPLETED $T0 FAILURE FAILURE)]"
check "more runs than one page holds is unknown, and holds" 0 "pending" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | jq -c '.checkRuns.totalCount = 150')]"
check "...unless a fetched run is already red" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE | jq -c '.checkRuns.totalCount = 150')]"
check "more suites than one page, with every covered workflow in it, does not hold" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "" 101
check "...but with a covered workflow missing from it, holds: it may be on the next page" 0 "pending" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$BASE_TWO" 101
check "...and missing it is, when the page holds every suite" 0 "missing" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$BASE_TWO" 1
check "a moved head is moved" 0 "moved" bash -c '. "$1"; ready_ci_grade h9 <<<"$2"' _ "$ROOT/lib/ready-ci.sh" \
  "$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]")"
check "no commit at all is moved" 0 "moved" bash -c '. "$1"; ready_ci_grade h1 <<<"$2"' _ "$ROOT/lib/ready-ci.sh" \
  '{"data":{"repository":{"pullRequest":{"commits":{"nodes":[]}}}}}'
# Round 3: triggers in every form, the bounds, events and other apps.
ev() { jq -c --arg e "$1" '.workflowRun.event = $e'; }   # set a suite's event
base_of() { printf '[%s]' "$(wf_entry "$CI" "$1")"; }    # one-file default branch
for form in \
  $'on: {pull_request: {types: [opened]}, push: {branches: [main]}}' \
  $'on: ["pull_request", "push"]' \
  $'on:\n  \'pull_request\':\n    types: [opened]' \
  $'"on":\n  - pull_request' \
  $'on: pull_request_target' \
  $'true:\n  pull_request:'; do
  check "a trigger written as ${form//$'\n'/ } is covered" 0 "missing" \
    grade "[]" "" 2026-12-10T10:00:00Z "$(base_of $'# category: test\n'"$form"$'\njobs: {}\n')"
done
check "a push-only workflow whose script names pull_request is not covered" 0 "none" \
  grade "[]" "" 2026-12-10T10:00:00Z "$(base_of $'# category: test\non: push\njobs:\n  a:\n    steps:\n      - run: if [ "$E" = pull_request ]; then :; fi\n')"
check "a commented-out trigger is not one" 0 "none" \
  grade "[]" "" 2026-12-10T10:00:00Z "$(base_of $'# category: test\non:\n  # pull_request:\n  push:\n')"
check "a build workflow on pull requests is not required to report" 0 "none" \
  grade "[]" "" 2026-12-10T10:00:00Z "$(base_of $'# category: build\non:\n  pull_request:\n')"
check "...nor a deploy one" 0 "none" \
  grade "[]" "" 2026-12-10T10:00:00Z "$(base_of $'# category: deploy\non:\n  pull_request:\n')"
check "...but its red still reddens" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE)]" "" 2026-12-10T10:00:00Z "$(base_of $'# category: build\non:\n  pull_request:\n')"
check "a workflow file the default branch could not serve holds" 0 "pending" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z '[{"path":".github/workflows/ci.yml","object":{"text":null}}]'
check "a suite cancelled with no runs is red" 0 "red" grade "[$(suite $CI COMPLETED $T0 CANCELLED)]"
check "a suite timed out with no runs is red" 0 "red" grade "[$(suite $CI COMPLETED $T0 TIMED_OUT)]"
check "another app's red from before the ready moment is still red" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite "" COMPLETED $OLD FAILURE FAILURE | jq -c '.app.slug = "circleci"')]"
check "...while an Actions suite from before it does not count" 0 "missing" grade "[$(suite $CI COMPLETED $OLD FAILURE FAILURE)]"
check "an Actions suite within a minute before the ready moment counts (clock skew)" 0 "green" \
  grade "[$(suite $CI COMPLETED 2026-12-10T09:59:01Z SUCCESS SUCCESS)]"
check "...but not one more than a minute before it" 0 "missing" grade "[$(suite $CI COMPLETED 2026-12-10T09:58:59Z SUCCESS SUCCESS)]"
check "opened ready: the opening bounds the suites (none from before the PR)" 0 "missing" \
  grade "[$(suite $CI COMPLETED 2026-12-10T07:00:00Z SUCCESS SUCCESS)]" "" ""
check "...and a suite since the opening counts" 0 "green" grade "[$(suite $CI COMPLETED 2026-12-10T08:00:30Z SUCCESS SUCCESS)]" "" ""
check "a push suite and a PR suite at one head: red from the older one still counts" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE | ev pull_request),$(suite $CI COMPLETED 2026-12-10T10:05:00Z SUCCESS SUCCESS | ev push)]"
check "...but a newer green PR rerun clears an older red push suite" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE | ev push),$(suite $CI COMPLETED 2026-12-10T10:05:00Z SUCCESS SUCCESS | ev pull_request)]"
check "...unless the push suite is the newer" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | ev pull_request),$(suite $CI COMPLETED 2026-12-10T10:05:00Z FAILURE FAILURE | ev push)]"
check "...a suite whose event is unread counts as a push" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE),$(suite $CI COMPLETED 2026-12-10T10:05:00Z SUCCESS SUCCESS | ev pull_request)]"
check "...and a same-second push and PR suite: the worse" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | ev pull_request),$(suite $CI COMPLETED $T0 FAILURE FAILURE | ev push)]"
check "a cancelled suite beside a same-instant green suite of its file is superseded" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED | ev pull_request),$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | ev pull_request)]"
check "...and one with a newer green of its event family is superseded (pull_request_target is pull_request's)" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED | ev pull_request),$(suite $CI COMPLETED 2026-12-10T10:05:00Z SUCCESS SUCCESS | ev pull_request_target)]"
check "...and a same-instant pull_request_target green supersedes a pull_request cancel (one family)" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED | ev pull_request),$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | ev pull_request_target)]"
check "...a push's green never supersedes a PR cancel" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED | ev pull_request),$(suite $CI COMPLETED 2026-12-10T10:05:00Z SUCCESS SUCCESS | ev push)]"
check "...nor a same-instant PR green a push cancel" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED | ev push),$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | ev pull_request)]"
check "...a push cancel is superseded by a newer push green" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED | ev push),$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | ev push)]"
check "...a cancel that is the only suite of its file stays red" 0 "red" grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED)]"
check "...or the newest" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | ev pull_request),$(suite $CI COMPLETED 2026-12-10T10:05:00Z CANCELLED CANCELLED | ev pull_request)]"
check "...a cancel beside a newer red stays red" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED | ev pull_request),$(suite $CI COMPLETED 2026-12-10T10:05:00Z FAILURE FAILURE | ev pull_request)]"
check "...another file's green supersedes nothing" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED),$(suite .github/workflows/x.yml COMPLETED 2026-12-10T10:05:00Z SUCCESS SUCCESS)]"
check "...nor does a newer cancel" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 CANCELLED CANCELLED),$(suite $CI COMPLETED 2026-12-10T10:05:00Z CANCELLED CANCELLED)]"
check "another app: its newest suite at the head is its word" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite "" COMPLETED $OLD FAILURE FAILURE | jq -c '.app.slug = "circleci"'),$(suite "" COMPLETED $T0 SUCCESS SUCCESS | jq -c '.app.slug = "circleci"')]"
check "...and an older green beside a newer red is red" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite "" COMPLETED $OLD SUCCESS SUCCESS | jq -c '.app.slug = "circleci"'),$(suite "" COMPLETED $T0 FAILURE FAILURE | jq -c '.app.slug = "circleci"')]"
check "within one event the newest suite is still the word" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 FAILURE FAILURE | ev pull_request),$(suite $CI COMPLETED 2026-12-10T10:05:00Z SUCCESS SUCCESS | ev pull_request)]"
check "an Actions suite the token cannot place (no workflow run) never satisfies CI" 0 "missing" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS | jq -c '.workflowRun = null')]"
check "a head the pull request no longer names is moved" 0 "moved" \
  bash -c '. "$1"; ready_ci_grade h1 <<<"$2"' _ "$ROOT/lib/ready-ci.sh" \
  "$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" | jq -c '.data.repository.pullRequest.headRefOid = "h2"')"
check "...(the head is the PR's headRefOid, not the last listed commit)" 0 "pending" \
  bash -c '. "$1"; ready_ci_grade h1 <<<"$2"' _ "$ROOT/lib/ready-ci.sh" \
  "$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" | jq -c '.data.repository.pullRequest.commits.nodes[0].commit.oid = "h0"')"

# No workflows directory, and workflows that do not run on ready_for_review.
check "a default branch with no .github/workflows at all is no PR CI" 0 "none" grade "[]" "" 2026-12-10T10:00:00Z nodir
check "...whatever other apps say, it is their word" 0 "green" \
  grade "[$(suite "" COMPLETED $T0 SUCCESS SUCCESS | jq -c '.app.slug = "circleci"')]" "" 2026-12-10T10:00:00Z nodir
DEFAULT_YML=$'# category: test\non:\n  pull_request:\n'
check "a covered workflow on default types (no ready_for_review): its run at the head counts whenever it ran" 0 "green" \
  grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$(base_of "$DEFAULT_YML")"
check "...and its red, from before the ready moment, too" 0 "red" \
  grade "[$(suite $CI COMPLETED $OLD FAILURE FAILURE)]" "" 2026-12-10T10:00:00Z "$(base_of "$DEFAULT_YML")"
check "...a list trigger is default types too" 0 "green" \
  grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$(base_of $'on: [push, pull_request]\n')"
check "...a block list of types without ready_for_review too" 0 "green" \
  grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$(base_of $'on:\n  pull_request:\n    types:\n      - opened\n      - synchronize\n')"
check "...but one that names ready_for_review is bounded by the ready moment" 0 "missing" \
  grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$(base_of $'on:\n  pull_request:\n    types:\n      - opened\n      - ready_for_review\n')"
check "...and types it cannot read count as naming it" 0 "missing" \
  grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$(base_of $'on:\n  pull_request:\n    types: *t\n')"
check "...while types in an inline on: map are read: default types there are unbounded" 0 "green" \
  grade "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$(base_of $'on: {pull_request: {types: [opened]}}\n')"
check "the files that do not name ready_for_review are listed for the sweep's warning" 0 ".github/workflows/ci.yml" \
  bash -c '. "$1"; ready_ci_unbounded <<<"$2"' _ "$ROOT/lib/ready-ci.sh" "$(head_payload "[]" "" 2026-12-10T10:00:00Z "$(base_of "$DEFAULT_YML")")"
check_absent "...and the ones that do are not" 0 "ci.yml" \
  bash -c '. "$1"; ready_ci_unbounded <<<"$2"' _ "$ROOT/lib/ready-ci.sh" "$(head_payload "[]")"
# Trigger forms (round 4).
check "a column-0 sequence under on: is a trigger list" 0 "missing" grade "[]" "" 2026-12-10T10:00:00Z "$(base_of $'on:\n- push\n- pull_request\n')"
check "an alias for on: is unknown, and holds" 0 "pending" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$(base_of $'x: &t\n  pull_request:\non: *t\n')"
for k in housekeeping release build deploy; do
  check "...but not in a $k file, which is never covered (ci=ready)" 0 "green" \
    grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z \
    "[$(wf_entry "$CI" "$CI_YML"),$(wf_entry .github/workflows/x.yml "# category: $k"$'\nx: &t\n  pull_request:\non: *t\n')]"
done
for form in $'on:\n  push:\n    branches: [pull_request]\n' $'on:\n  push:\n    paths:\n      - "pull_request/**"\n' \
  $'on:\n  push:\n    tags: [pull_request_target]\n' $'name: "on: pull_request"\non: push\n' $'  on:\n    pull_request:\n'; do
  check "a pull_request that is not a trigger key or item (${form//$'\n'/ }) does not cover" 0 "none" \
    grade "[]" "" 2026-12-10T10:00:00Z "$(base_of "$form")"
done
check "a labeler on pull_request_target types [opened] is not covered: it never runs on a ready moment" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z \
  "[$(wf_entry "$CI" "$CI_YML"),$(wf_entry .github/workflows/labeler.yml $'name: Labeler\non:\n  pull_request_target:\n    types: [opened]\n')]"
check "...but its red still reddens" 0 "red" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite .github/workflows/labeler.yml COMPLETED $T0 FAILURE FAILURE)]" "" 2026-12-10T10:00:00Z \
  "[$(wf_entry "$CI" "$CI_YML"),$(wf_entry .github/workflows/labeler.yml $'name: Labeler\non:\n  pull_request_target:\n    types: [opened]\n')]"
check "...a pull_request_target on synchronize is covered" 0 "missing" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z \
  "[$(wf_entry "$CI" "$CI_YML"),$(wf_entry .github/workflows/labeler.yml $'on:\n  pull_request_target:\n    types: [opened, synchronize]\n')]"
check "...and # category: housekeeping takes it out, red and all" 0 "green" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite .github/workflows/labeler.yml COMPLETED $T0 FAILURE FAILURE)]" "" 2026-12-10T10:00:00Z \
  "[$(wf_entry "$CI" "$CI_YML"),$(wf_entry .github/workflows/labeler.yml $'# category: housekeeping\non:\n  pull_request_target:\n')]"
check "a deploy workflow's pending blocks (rerun it, or recategorise it housekeeping)" 0 "pending" \
  grade "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite .github/workflows/deploy.yml IN_PROGRESS $T0 - -)]" "" 2026-12-10T10:00:00Z \
  "[$(wf_entry "$CI" "$CI_YML"),$(wf_entry .github/workflows/deploy.yml $'# category: deploy\non:\n  pull_request:\n')]"

# Round 5: the reader's types, BOM, comments and child values.
facts() { printf '%b' "$1" | bash -c '. "$1"; ready_ci_workflow_facts' _ "$ROOT/lib/ready-ci.sh" | tr '\037' '|'; }
check "types as same-indent items are read (bounded)" 0 "|yes||yes" facts 'on:\n  pull_request:\n    types:\n    - opened\n    - ready_for_review\n'
check "...and a pull_request_target on synchronize, same-indent, covers" 0 "|yes||no" \
  facts 'on:\n  pull_request_target:\n    types:\n    - opened\n    - synchronize\n'
check "...with a comment among them" 0 "|yes|" facts 'on:\n  pull_request_target:\n    types:\n    # sync too\n    - synchronize\n'
check "...on labeled only, does not" 0 "|no|" facts 'on:\n  pull_request_target:\n    types:\n    - labeled\n'
for form in 'types: [opened,\n      synchronize]' 'types: *t' 'types: >\n      labeled'; do
  check "pull_request_target types written ${form//\\n/ } are unread, and cover" 0 "|yes||unknown" \
    facts "on:\n  pull_request_target:\n    $form\n"
  check "...pull_request's are bounded unknown (the grade reads it as bounded)" 0 "|yes||unknown" \
    facts "on:\n  pull_request:\n    $form\n"
done
check "a quoted types key is read" 0 "|no|" facts 'on:\n  pull_request_target:\n    "types": [labeled]\n'
check "a one-line map as the trigger's value is read" 0 "|no|" facts 'on:\n  pull_request_target: {types: [labeled]}\n'
check "...and inside an inline on: map alike" 0 "|no|" facts 'on: {pull_request_target: {types: [labeled]}}\n'
check "...where synchronize covers" 0 "|yes|" facts 'on: {pull_request_target: {types: [opened, synchronize]}}\n'
check "...and ready_for_review bounds pull_request" 0 "|yes||yes" facts 'on: {push: {}, pull_request: {types: [ready_for_review]}}\n'
check "...while default types there do not" 0 "|yes||no" facts 'on: {push: {}, pull_request: {types: [opened]}}\n'
check "...and an alias value there is unread" 0 "|yes||unknown" facts 'on: {pull_request: *pr}\n'
check "...and its ready_for_review bounds pull_request" 0 "|yes||yes" facts 'on:\n  pull_request: {types: [ready_for_review]}\n'
check "a child value that is not a map or null is unread (M4)" 0 "|yes||unknown" facts 'on:\n  pull_request: *pr\n'
check "...as is one on pull_request_target, which then covers" 0 "|yes||unknown" facts 'on:\n  pull_request_target: *prt\n'
check "...null and {} are no value" 0 "|yes||no" facts 'on:\n  pull_request: null\n  push: ~\n'
check "empty types are the default" 0 "|yes|" facts 'on:\n  pull_request_target:\n    types: []\n'
check "a trailing comment on a trigger is not a trigger (M8)" 0 "|no|" facts 'on: push # pull_request later\n'
check "...nor in a block" 0 "|no|" facts 'on:\n  push: # pull_request\n'
check "...and a trigger before a comment is" 0 "|yes|" facts 'on: pull_request # ci\n'
check "a UTF-8 byte-order mark is dropped before on:" 0 "|yes|" facts '\xef\xbb\xbfon: pull_request\n'
check "...and before the category" 0 "housekeeping|yes|" facts '\xef\xbb\xbf# category: housekeeping\non: pull_request\n'
check "a merge key under on: is unknown" 0 "|unknown|" facts 'on:\n  <<: *trig\n'
check "an explicit ? key is unknown" 0 "|unknown|" facts '? on\n: pull_request\n'

READY_EPOCH="$(date -u -d 2026-12-10T10:00:00Z +%s)"
word() { ready_ci_word h1 "$1" <<<"$2"; }
NOTRUN="$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SKIPPED)]")"
NONE="$(head_payload "[$HK]" "" 2026-12-10T10:00:00Z "$BASE_NONE")"
MISSING="$(head_payload "[$HK]")"
check "no CI inside the grace holds as pending" 0 "pending" word "$((READY_EPOCH + 899))" "$NONE"
check "...and after 15 minutes from the ready moment reads as no CI" 0 "noci" word "$((READY_EPOCH + 900))" "$NONE"
check "missing CI inside the grace is missing" 0 "missing" word "$((READY_EPOCH + 899))" "$MISSING"
check "...and after it is missing-late, never no CI" 0 "missing-late" word "$((READY_EPOCH + 99999))" "$MISSING"
check "all skipped never expires: CI exists and has not run" 0 "notrun" word "$((READY_EPOCH + 99999))" "$NOTRUN"
# The way out of a covered workflow that never reports: a maintainer's ci:waived.
wev() { # who at [typename] [label] → one LabeledEvent
  jq -cn --arg who "$1" --arg at "$2" --arg t "${3:-User}" --arg l "${4:-ci:waived}" \
    '{createdAt: $at, actor: (if $who == "" then null else {__typename: $t, login: $who} end), label: {name: $l}}'
}
waivers() { # payload events-json [label-present] → the payload with those events
  jq -c --argjson ev "$2" --arg on "${3:-yes}" '.data.repository.pullRequest
    |= (.waivers = {nodes: $ev} | .labels = {nodes: (if $on == "yes" then [{name: "ci:waived"}] else [] end)})' <<<"$1"
}
waive() { waivers "$1" "[$(wev "$2" "$3" "${5:-User}")]" "${4:-yes}"; } # payload who at [label-present] [typename]
wword() { READY_CI_MAINTAINERS="$1" ready_ci_word h1 "$2" <<<"$3"; }
LATE=$((READY_EPOCH + 99999))
W=2026-12-10T10:30:00Z
# ci.yml reported green at 10:00:05; e2e.yml, covered too, never reported.
HALF="$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$BASE_TWO")"
check "a maintainer's ci:waived after the head's first suite waives a missing workflow" 0 "waived" \
  wword "maint-bot" "$LATE" "$(waive "$HALF" maint-bot $W)"
check "...which both gates read as mergeable" 0 "" ready_ci_mergeable waived
check "...even inside the grace" 0 "waived" wword "maint-bot" "$((READY_EPOCH + 10))" "$(waive "$HALF" maint-bot 2026-12-10T10:00:06Z)"
check "logins compare without case, the actor's" 0 "waived" wword "maint-bot" "$LATE" "$(waive "$HALF" Maint-Bot $W)"
check "...and the conf's" 0 "waived" wword "Maint-Bot" "$LATE" "$(waive "$HALF" maint-bot $W)"
check "an App (a Bot actor) never waives, whatever its login" 0 "missing-late" \
  wword "maint-bot" "$LATE" "$(waive "$HALF" maint-bot $W yes Bot)"
check "a deleted actor never waives" 0 "missing-late" wword "maint-bot" "$LATE" "$(waive "$HALF" "" $W)"
check "ci:waived from someone not the maintainer is ignored" 0 "missing-late" wword "maint-bot" "$LATE" "$(waive "$HALF" builder-bot $W)"
check "ci:waived from before the ready moment has lapsed" 0 "missing-late" wword "maint-bot" "$LATE" "$(waive "$HALF" maint-bot 2026-12-10T09:30:00Z)"
check "...from before the head's first suite too" 0 "missing-late" wword "maint-bot" "$LATE" "$(waive "$HALF" maint-bot 2026-12-10T10:00:03Z)"
check "...or the head commit's date" 0 "missing-late" wword "maint-bot" "$LATE" \
  "$(waive "$(jq -c '.data.repository.pullRequest.commits.nodes[0].commit.committedDate = "2026-12-10T10:40:00Z"' <<<"$HALF")" maint-bot $W)"
check "...or a force-push of the head" 0 "missing-late" wword "maint-bot" "$LATE" \
  "$(waive "$(jq -c '.data.repository.pullRequest.pushes = {nodes: [{createdAt: "2026-12-10T10:40:00Z", afterCommit: {oid: "h1"}}]}' <<<"$HALF")" maint-bot $W)"
check "...but a force-push of another head is not this head's arrival" 0 "waived" wword "maint-bot" "$LATE" \
  "$(waive "$(jq -c '.data.repository.pullRequest.pushes = {nodes: [{createdAt: "2026-12-10T10:40:00Z", afterCommit: {oid: "h0"}}]}' <<<"$HALF")" maint-bot $W)"
check "ci:waived since removed is ignored" 0 "missing-late" wword "maint-bot" "$LATE" "$(waive "$HALF" maint-bot $W no)"
check "the newest application is the word: a stranger relabelling after the maintainer" 0 "missing-late" \
  wword "maint-bot" "$LATE" "$(waivers "$HALF" "[$(wev maint-bot $W),$(wev mallory 2026-12-10T10:40:00Z)]")"
check "...and the maintainer relabelling after a stranger" 0 "waived" \
  wword "maint-bot" "$LATE" "$(waivers "$HALF" "[$(wev mallory $W),$(wev maint-bot 2026-12-10T10:40:00Z)]")"
check "...other labels' events are not ci:waived's" 0 "waived" \
  wword "maint-bot" "$LATE" "$(waivers "$HALF" "[$(wev maint-bot $W),$(wev mallory 2026-12-10T10:40:00Z User bug)]")"
check "with no maintainer named, nothing waives" 0 "missing-late" wword "" "$LATE" "$(waive "$HALF" maint-bot $W)"
check "nothing ran at all at the head: never waived" 0 "missing-late" \
  wword "maint-bot" "$LATE" "$(waive "$(head_payload "[$HK]" "" 2026-12-10T10:00:00Z "$BASE_TWO")" maint-bot $W)"
check "one workflow missing, the other all skipped: not run, never waived" 0 "notrun" \
  wword "maint-bot" "$LATE" "$(waive "$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SKIPPED)]" "" 2026-12-10T10:00:00Z "$BASE_TWO")" maint-bot $W)"
check "...nor red" 0 "red" \
  wword "maint-bot" "$LATE" "$(waive "$(head_payload "[$(suite $CI COMPLETED $T0 FAILURE FAILURE)]" "" 2026-12-10T10:00:00Z "$BASE_TWO")" maint-bot $W)"
check "...nor pending" 0 "pending" \
  wword "maint-bot" "$LATE" "$(waive "$(head_payload "[$(suite $CI IN_PROGRESS $T0 - -)]" "" 2026-12-10T10:00:00Z "$BASE_TWO")" maint-bot $W)"
check "...nor another app's red" 0 "red" wword "maint-bot" "$LATE" \
  "$(waive "$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite "" COMPLETED $T0 FAILURE FAILURE | jq -c '.app.slug = "circleci"')]" "" 2026-12-10T10:00:00Z "$BASE_TWO")" maint-bot $W)"
check "...nor another app's skips" 0 "notrun" wword "maint-bot" "$LATE" \
  "$(waive "$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS),$(suite "" COMPLETED $T0 SUCCESS SKIPPED | jq -c '.app.slug = "circleci"')]" "" 2026-12-10T10:00:00Z "$BASE_TWO")" maint-bot $W)"
printf 'maintainer=maint-bot other-1\nci=ready\n' >"$TMP/waivers.conf"
wv() { printf '[%s]\n' "$(ready_ci_waivers "$1")"; }
check "the waivers are the maintainer= logins" 0 "[maint-bot other-1]" wv "$TMP/waivers.conf"
printf 'maintainer=maint-bot\nmaintainer=x\n' >"$TMP/waivers.conf"
check "...and a doubled line is an error, as in the gate" 2 "duplicate maintainer= line" ready_ci_waivers "$TMP/waivers.conf"
printf 'maintainer=a;b\n' >"$TMP/waivers.conf"
check "...as is a malformed login" 2 "malformed maintainer login" ready_ci_waivers "$TMP/waivers.conf"
printf 'maintainer=*\n' >"$TMP/waivers.conf"
check "...a glob is no login, and never expands" 2 "malformed maintainer login '*'" ready_ci_waivers "$TMP/waivers.conf"
printf 'ci=ready\n' >"$TMP/waivers.conf"
check "...and no line is no waivers" 0 "[]" wv "$TMP/waivers.conf"
check "an unreadable ready moment never starts the clock" 0 "pending" word "$((READY_EPOCH + 9999))" \
  "$(jq -c '.data.repository.pullRequest.timelineItems.nodes = [] | .data.repository.pullRequest.createdAt = null' <<<"$NONE")"
check "...with no ready event, the pull request's opening starts it" 0 "noci" word "$((READY_EPOCH + 1))" \
  "$(jq -c '.data.repository.pullRequest.timelineItems.nodes = [] | .data.repository.pullRequest.createdAt = "2026-12-10T09:00:00Z"' <<<"$NONE")"
check "a green head is green at once" 0 "green" word "$READY_EPOCH" "$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]")"
check "an unparseable payload holds" 0 "pending" word "$READY_EPOCH" "not json"
check "only green, no CI and waived are mergeable" 0 "green noci waived" bash -c '. "$1"; for w in green noci waived red pending notrun missing missing-late moved ""; do
  ready_ci_mergeable "$w" && printf "%s " "$w"; done; echo' _ "$ROOT/lib/ready-ci.sh"

gate_probe() { # $1 = READY_CI, $2 = CI_MODE → decide_state and the auto-merge verdict, over a mergeable approved round
  # shellcheck disable=SC2317,SC2329 # stand-ins the sourced reconciler calls
  round_state() { echo state:needs-human; }
  # shellcheck disable=SC2317,SC2329
  blockers() { :; }
  # shellcheck disable=SC2317,SC2329
  is_fleet_login() { return 0; }
  READY_CI="$1" CI_MODE="$2" AUTO_MERGE=squash MERGEABLE=MERGEABLE AUTHOR=author LABELS=""
  printf '%s %s\n' "$(decide_state)" "$(auto_merge_verdict "$(decide_state)")"
}
check "ci=ready: green CI at the head is mergeable" 0 "state:needs-human MERGE" reconcile gate_probe green ready
check "...not run yet is held, and never pressed" 0 "state:addressing SKIP:state" reconcile gate_probe notrun ready
check "...pending is held" 0 "state:addressing SKIP:state" reconcile gate_probe pending ready
check "...no CI after the grace proceeds, as crew's engine does" 0 "state:needs-human MERGE" reconcile gate_probe noci ready
check "...a missing workflow a maintainer waived proceeds" 0 "state:needs-human MERGE" reconcile gate_probe waived ready
check "...red is held" 0 "state:addressing SKIP:state" reconcile gate_probe red ready
check "...a moved head is held" 0 "state:addressing SKIP:state" reconcile gate_probe moved ready
check "...an unread grade is held" 0 "state:addressing SKIP:state" reconcile gate_probe "" ready
check "...a covered workflow missing past the grace is held" 0 "state:addressing SKIP:state" reconcile gate_probe missing-late ready
press_probe() { # the auto-merge verdict handed state:needs-human directly
  # shellcheck disable=SC2317,SC2329
  is_fleet_login() { return 0; }
  READY_CI="$1" CI_MODE=ready AUTO_MERGE=squash MERGEABLE=MERGEABLE AUTHOR=author LABELS=""
  auto_merge_verdict state:needs-human
}
check "...and the press asks again, whatever the state said: pending" 0 "SKIP:ci-not-run" reconcile press_probe pending
check "...red" 0 "SKIP:ci-not-run" reconcile press_probe red
check "...no CI after the grace presses" 0 "MERGE" reconcile press_probe noci
check "...a covered workflow missing past the grace does not" 0 "SKIP:ci-not-run" reconcile press_probe missing-late
check "...not run" 0 "SKIP:ci-not-run" reconcile press_probe notrun
check "...green presses" 0 "MERGE" reconcile press_probe green
check "ci=push reads as before" 0 "state:needs-human MERGE" reconcile gate_probe "" push
# The sweep's call site, end to end over a stubbed GraphQL read.
sweep_ci() { # $1 = payload ("" fails the read), $2 = CHECKS before, $3 = CI_MODE, $4 = DRAFT, [$5 = seconds after ready] → READY_CI CHECKS
  # shellcheck disable=SC2317,SC2329 # called by the sourced reconciler
  gh() { [ -n "$SWEEP_PAYLOAD" ] || return 1; printf '%s\n' "$SWEEP_PAYLOAD"; }
  SWEEP_PAYLOAD="$1" CHECKS="$2" CI_MODE="$3" DRAFT="$4" HEAD_SHA=h1 NOW_EPOCH="$((READY_EPOCH + ${5:-60}))"
  reconcile_ready_ci 7 >/dev/null 2>&1
  printf '%s %s\n' "${READY_CI:-(none)}" "$CHECKS"
}
GREEN_HEAD="$(head_payload "[$(suite $CI COMPLETED $T0 SUCCESS SUCCESS)]")"
check "the sweep grades a ready head's suites, and green leaves the rollup's word" 0 "green SUCCESS" \
  reconcile sweep_ci "$GREEN_HEAD" SUCCESS ready false
check "...a rollup green over the draft run's skips is held" 0 "notrun PENDING" reconcile sweep_ci "$NOTRUN" SUCCESS ready false
check "...a red suite reddens it" 0 "red FAILURE" \
  reconcile sweep_ci "$(head_payload "[$(suite $CI COMPLETED $T0 FAILURE FAILURE)]")" SUCCESS ready false
check "...an unreadable read holds, never greens" 0 "pending PENDING" reconcile sweep_ci "" SUCCESS ready false
check "...a covered workflow missing past the grace is held" 0 "missing-late PENDING" \
  reconcile sweep_ci "$MISSING" SUCCESS ready false 99999
check "...no CI past the grace proceeds on the rollup's word" 0 "noci SUCCESS" \
  reconcile sweep_ci "$NONE" SUCCESS ready false 99999
check "under ci=push the sweep reads no suites" 0 "(none) SUCCESS" reconcile sweep_ci "$NOTRUN" SUCCESS push false
# The sweep's own read of the maintainer= line, end to end through the waiver.
WAIVED_HALF="$(waive "$HALF" maint-bot $W)"
waive_probe() { # conf lines... → the sweep's word over WAIVED_HALF, or the load's rc
  printf '%s\n' "$@" >"$TMP/sweep.conf"
  load_ready_ci_conf "$TMP/sweep.conf" 2>/dev/null || { echo "rc=$?"; return 0; }
  sweep_ci "$WAIVED_HALF" SUCCESS "$CI_MODE" false 99999
}
check "the sweep reads maintainer= and lets the maintainer's waiver through" 0 "waived SUCCESS" \
  reconcile waive_probe "maintainer=maint-bot" "ci=ready"
check "...a waiver from a login the line does not name is held" 0 "missing-late PENDING" \
  reconcile waive_probe "maintainer=someone-else" "ci=ready"
check "...a malformed maintainer= line is an error, as in the gate" 0 "rc=2" \
  reconcile waive_probe "maintainer=a;b" "ci=ready"
check "...as is a doubled one" 0 "rc=2" reconcile waive_probe "maintainer=maint-bot" "maintainer=x" "ci=ready"
check "...but under ci=push the sweep does not read it" 0 "(none) SUCCESS" reconcile waive_probe "maintainer=a;b"
unbounded_probe() {
  # shellcheck disable=SC2317,SC2329 # called by the sourced reconciler
  gh() { printf '%s\n' "$SWEEP_PAYLOAD"; }
  SWEEP_PAYLOAD="$(head_payload "[$(suite $CI COMPLETED $OLD SUCCESS SUCCESS)]" "" 2026-12-10T10:00:00Z "$(base_of $'# category: test\non:\n  pull_request:\n')")"
  CHECKS=SUCCESS CI_MODE=ready DRAFT=false HEAD_SHA=h1 NOW_EPOCH="$((READY_EPOCH + 60))"
  { reconcile_ready_ci 7; reconcile_ready_ci 8; } >/dev/null 2>"$TMP/unbounded.err"
  grep -c 'do not name ready_for_review' "$TMP/unbounded.err"
  echo "$READY_CI"
}
check "a covered workflow without ready_for_review is warned about once per sweep, and graded at the head" 0 $'1\ngreen' \
  reconcile unbounded_probe
check "a draft reads no suites" 0 "(none) SUCCESS" reconcile sweep_ci "$NOTRUN" SUCCESS ready true
check "the no-CI warning is once per sweep, for the repository" 0 'if [ -z "$NOCI_WARNED" ]; then' \
  cat "$ROOT/actions/labels-reconcile/labels-reconcile.sh"
check "the sweep grades suites only under ci=ready, and only ever holds or reddens the rollup" 0 \
  'red) CHECKS=FAILURE ;;' cat "$ROOT/actions/labels-reconcile/labels-reconcile.sh"
check "the reconciler's sourced default is push" 0 "push" \
  bash -c '. "$1"; echo "$CI_MODE"' _ "$ROOT/actions/labels-reconcile/labels-reconcile.sh"
addressing_probe() {
  REVIEWS_JSON="$CLOSED_BLOCK"
  reconcile_round_close_draft 7 >/dev/null
  decide_state
}
check "the draft it leaves reads state:addressing" 0 "state:addressing" reconcile addressing_probe

# ---- the guide's stubs ------------------------------------------------------
GUIDE="$ROOT/docs/CONSUMERS.md"
block_after() { # $1 = lead-in regex → the yaml block after it
  awk -v lead="$1" '$0 ~ lead { armed = 1; next }
       armed && /^```yaml$/ { inblock = 1; next }
       inblock && /^```$/ { exit }
       inblock' "$GUIDE"
}
block_after '^ran, as crew does, and warns once per sweep that it should:$' >"$TMP/ci-stub.yml"
block_after '^`ci=ready`:$' >"$TMP/crew-stub.yml"
block_after '^and the job to its `jobs:`:$' >"$TMP/job-overlay.yml"
check "the guide publishes a minimal CI under ci=ready" 0 "types: [opened, reopened, ready_for_review]" cat "$TMP/ci-stub.yml"
check "...with no synchronize" 1 "" grep -n synchronize "$TMP/ci-stub.yml"
check "...a draft gate on the job, read from the event and never from a job's output" 0 \
  "if: github.event.pull_request.draft != true" cat "$TMP/ci-stub.yml"
check "...a draft-payload run in a group of its own, so it never cancels a ready run" 0 \
  "-\${{ github.event.pull_request.draft && 'draft' || 'ready' }}" cat "$TMP/ci-stub.yml"
check "...and a per-PR group that cancels on pull requests only" 0 \
  "cancel-in-progress: \${{ github.event_name == 'pull_request' }}" cat "$TMP/ci-stub.yml"
check "ceremony's own CI keeps running on every push until the conversion is checked live" 1 "" \
  grep -n "types: \[opened, reopened, ready_for_review\]" "$ROOT/.github/workflows/ci.yml"
jobs_without_gate() { # $1 = workflow → the jobs with no draft gate in their if:
  awk '/^jobs:/ { on = 1; next }
       on && /^  [a-z][a-z-]*:$/ { if (job != "" && !gated) print job; job = $1; gated = 0; next }
       on && /^    if: .*github\.event\.pull_request\.draft != true/ { gated = 1 }
       END { if (job != "" && !gated) print job }' "$1"
}
check "...and the guide's minimal CI's" 0 "" jobs_without_gate "$TMP/ci-stub.yml"
check "ceremony runs ci=push: turning ci=ready on is an operator step" 0 "push" conf_ci "$ROOT/.github/labels.conf"
check "the driver=crew stub under ci=ready triggers on synchronize alone" 0 "    types: [synchronize]" \
  cat "$TMP/crew-stub.yml"
check "...keeps its sweep to a hand dispatch" 0 "    if: github.event_name == 'workflow_dispatch'" \
  cat "$TMP/crew-stub.yml"
red_set() { grep -o "fromJSON('\[[^]]*\]'), github.event.workflow_run.conclusion" "$1" | head -n 1 |
  sed "s/fromJSON('\[//; s/\]').*//; s/\"//g; s/,/ /g"; }
# The reconciler probes above source this lib again, in subshells only.
# shellcheck disable=SC2031
RED_SET="$RED_CONCLUSIONS"
check "the job overlay's red set is the script's" 0 "$RED_SET" red_set "$TMP/job-overlay.yml"
check "...and the driver=crew stub's" 0 "$RED_SET" red_set "$TMP/crew-stub.yml"
check "...and the dogfood's" 0 "$RED_SET" red_set "$ROOT/.github/workflows/self-housekeeping.yml"
check "the job overlay grants pull-requests: write and two reads, nothing more" 0 \
  "      contents: read        # labels.conf through the API — never the head
      pull-requests: write  # convertPullRequestToDraft
      actions: read         # this run's own creation time: when the push happened" cat "$TMP/job-overlay.yml"
check "...and the driver=crew stub the same (the push's clock needs actions: read)" 0 \
  "      actions: read         # this run's own creation time: when the push happened" cat "$TMP/crew-stub.yml"
if command -v actionlint >/dev/null 2>&1; then
  mkdir -p "$TMP/lint/.github/workflows"
  sed 's/@<pinned-tag>/@0.8.1/' "$TMP/crew-stub.yml" >"$TMP/lint/.github/workflows/housekeeping.yml"
  cp "$TMP/ci-stub.yml" "$TMP/lint/.github/workflows/ci.yml"
  check "the driver=crew stub under ci=ready and the minimal CI pass actionlint" 0 "" \
    bash -c 'cd "$1" && actionlint .github/workflows/housekeeping.yml .github/workflows/ci.yml' _ "$TMP/lint"
elif [ -n "${CEREMONY_REQUIRE_ACTIONLINT:-}" ]; then
  echo "FAIL: CEREMONY_REQUIRE_ACTIONLINT is set but actionlint is missing"
  FAIL=$((FAIL + 1))
fi

summary
