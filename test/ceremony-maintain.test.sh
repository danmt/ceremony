#!/usr/bin/env bash
# shellcheck disable=SC2016 # the bash -c and awk programs expand in the child, not here
set -u
export LC_ALL=C

# ceremony-maintain (#652): the engine tools' one entry point. Its interface —
# arguments, exit codes, the `maintain:` lines — is stable from 0.8.0, so the
# rows below pin it. The scripts it runs have suites of their own; here each
# step is recorded rather than run (run_step is replaced after sourcing), and
# `gh` is a stub that answers from fixture variables and logs every call.

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
source "$ROOT/test/harness.sh"

TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

MAINTAIN="$ROOT/bin/ceremony-maintain"

# ---- the gh stub --------------------------------------------------------------
mkdir -p "$TMP/bin"
cat >"$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$*" >>"$GH_LOG"
args="$*"
case "$args" in
  *"/commits/"*"/check-runs?"*)
    # The release-label runs at a head, through the caller's own --jq.
    [ -z "${STUB_FAIL_RUNS:-}" ] || exit 1
    jq_expr=""; prev=""
    for a in "$@"; do [ "$prev" = --jq ] && jq_expr="$a"; prev="$a"; done
    printf '%s' "${STUB_HEAD_RUNS:-{\"check_runs\":[]\}}" | "${STUB_JQ:-jq}" -r "$jq_expr" ;;
  *"-X POST"*"check-runs"*)
    printf 'POST check-runs\n' >>"$GH_LOG.order"; cat >>"$GH_LOG.posted"
    # The pending run may fail on its own: STUB_PENDING_RC.
    if [ -n "${STUB_PENDING_RC:-}" ] && grep -q in_progress "$GH_LOG.posted"; then exit "$STUB_PENDING_RC"; fi
    exit "${STUB_POST_RC:-0}" ;;
  "api repos/"*"/pulls/"*" --jq "*)
    # ceremony-maintain's read before the guard: the head.
    [ -z "${STUB_FAIL_PULL:-}" ] || exit 1
    printf '%s\n' "${STUB_HEAD:-sha8}" ;;
  "api graphql"*) [ -z "${STUB_FAIL_GRAPHQL:-}" ] || exit 1; printf '%s' "${STUB_PRS:-}" ;;
  *"issues?state=all"*) [ -z "${STUB_FAIL_MOVED:-}" ] || exit 1; printf '%s' "${STUB_MOVED:-}" ;;
  *"labels=blocked"*) printf '%s' "${STUB_BLOCKED:-}" ;;
  *"labels=epic"*) printf '%s' "${STUB_EPIC:-}" ;;
  *"/timeline"*) printf '%s' "${STUB_TIMELINE:-}" ;;
  *"/comments"*)
    # Applies the caller's own --jq to a JSON fixture, so the author filter
    # is the real one under test.
    jq_expr=""; prev=""
    for a in "$@"; do [ "$prev" = --jq ] && jq_expr="$a"; prev="$a"; done
    printf '%s' "${STUB_COMMENTS:-[]}" | "${STUB_JQ:-jq}" -r "$jq_expr" ;;
  "api user --jq .login") [ -n "${STUB_USER:-}" ] || exit 1; printf '%s\n' "$STUB_USER" ;;
  *"/issues/"*) printf '%s\n' "${STUB_ITEM:-}" ;;
  "api repos/"*" --jq .default_branch") [ -z "${STUB_FAIL_BRANCH:-}" ] || exit 1; printf 'main\n' ;;
  *) echo "gh stub: unexpected: $args" >&2; exit 9 ;;
esac
STUB
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"
export GH_LOG="$TMP/gh.log"
export GH_TOKEN=fixture-token

# A consumer tree: the checked-out default branch.
tree() { # $1 = dir, rest = extra labels.conf lines
  local dir="$1"
  shift
  mkdir -p "$dir/.github"
  {
    printf 'panel=bot-one bot-two\n'
    printf 'triage-actors=triage-bot\n'
    printf '%s\n' "$@"
  } >"$dir/.github/labels.conf"
}
tree "$TMP/crew" driver=crew
tree "$TMP/crew-planned" driver=crew planning=crew
tree "$TMP/actions" driver=actions
tree "$TMP/none"
tree "$TMP/typo" driver=crw
tree "$TMP/twice" driver=crew driver=crew
tree "$TMP/merging" driver=crew auto_merge=squash auto_merge_release=merge
tree "$TMP/bad-merge" driver=crew auto_merge=yes
export XDG_STATE_HOME="$TMP/state"
export CEREMONY_ACTOR=maintain-bot

# maintain ARGS... — the command with every step recorded, never run: one
# `STEP <name> <env and argv>` line per call.
maintain() {
  : >"$GH_LOG"
  : >"$GH_LOG.posted"
  : >"$GH_LOG.order"
  bash -c '
    . "$1"
    shift
    run_step() {
      local name="$1"; shift
      if [ "$name" = release-label ]; then
        # The guard: a check-run body at the head it judged, naming its argv.
        jq -nc --arg a "$*" --arg h "${STUB_VERDICT_HEAD:-sha8}" --arg e "${STUB_JUDGED-release=no}" \
          "{head_sha: \$h, conclusion: \"success\", argv: \$a} + (if \$e == \"\" then {} else {external_id: \$e} end)"
      else
        printf "STEP %s %s\n" "$name" "$*"
      fi
      printf "STEP %s\n" "$name" >>"$GH_LOG.order"
      [ "$name" != "${STUB_FAIL_STEP:-}" ] || return 1
      if [ "$name" = release-label ] && [ -n "${STUB_NOVERDICT_PR:-}" ]; then
        case " $* " in *" --pr $STUB_NOVERDICT_PR "*) return 2 ;; esac
        return 0
      fi
      if [ "$name" = release-label ] && [ -n "${STUB_GUARD_RC:-}" ]; then return "$STUB_GUARD_RC"; fi
      return "${STUB_STEP_RC:-0}"
    }
    [ -z "${STUB_GUARD:-}" ] || MAINTAIN_RELEASE_GUARD="$STUB_GUARD"
    main "$@"
  ' _ "$MAINTAIN" "$@"
}

NOW=1800000000
export MAINTAIN_NOW="$NOW"
iso() { date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ; }

# ---- usage and configuration: exit 2, nothing read ---------------------------
check "no --repo is a usage error" 2 "--repo OWNER/NAME is required" maintain --tree "$TMP/crew"
check "a malformed --repo is a usage error" 2 "must be OWNER/NAME" maintain --repo nope --tree "$TMP/crew"
check "--pr and --issue together are refused" 2 "exclusive" maintain --repo o/r --pr 1 --issue 2 --tree "$TMP/crew"
check "--pr must be a number" 2 "--pr must be a number" maintain --repo o/r --pr x --tree "$TMP/crew"
check "--cursor with --pr is refused" 2 "belong to a --repo pass" maintain --repo o/r --pr 1 --cursor v1.1.1 --tree "$TMP/crew"
check "an unknown flag is refused" 2 "unknown argument: --bogus" maintain --repo o/r --bogus
check "the --auto-merge flag is gone: policy is the repository's" 2 "unknown argument: --auto-merge" maintain --repo o/r --auto-merge squash --tree "$TMP/crew"
check "a bad auto_merge= in labels.conf is a configuration error" 2 "auto_merge=yes" maintain --repo o/r --tree "$TMP/bad-merge"
check "--lock-wait must be a number" 2 "--lock-wait must be a number" maintain --repo o/r --lock-wait soon --tree "$TMP/crew"
check "no GH_TOKEN is refused" 2 "GH_TOKEN is not set" env GH_TOKEN= bash "$MAINTAIN" --repo o/r --tree "$TMP/crew"
check "driver=crw is a configuration error" 2 "driver=crw" maintain --repo o/r --tree "$TMP/typo"
check "a second driver= line is a configuration error" 2 "duplicate driver= line" maintain --repo o/r --tree "$TMP/twice"
check "--help prints the exit codes and exits 0" 0 "3  this repository's driver is not crew" bash "$MAINTAIN" --help
maintain --repo o/r --tree "$TMP/typo" >/dev/null 2>&1
check "a configuration error reads nothing from GitHub" 0 "" test ! -s "$GH_LOG"

# ---- one sweeper: exit 3 unless driver=crew ----------------------------------
check "driver=actions stands down with exit 3" 3 "driver=actions" maintain --repo o/r --tree "$TMP/actions"
check "no driver line means actions: exit 3" 3 "driver=actions" maintain --repo o/r --tree "$TMP/none"
maintain --repo o/r --tree "$TMP/none" >/dev/null 2>&1
check "standing down reads nothing from GitHub" 0 "" test ! -s "$GH_LOG"

# ---- the cursor and the pass mode (pure) --------------------------------------
# shellcheck source=bin/ceremony-maintain
. "$MAINTAIN"
check "no cursor is a full pass from nothing" 0 "full 0" pass_mode "$NOW" "" no
check "a fresh cursor is incremental, looking back the lookback" 0 "incremental $((NOW - 300 - 360))" \
  pass_mode "$NOW" "v1.$((NOW - 300)).$((NOW - 1200))" no
check "an hour since the last full pass makes it full" 0 "full $((NOW - 300 - 360))" \
  pass_mode "$NOW" "v1.$((NOW - 300)).$((NOW - 3600))" no
check "--full forces a full pass" 0 "full" pass_mode "$NOW" "v1.$((NOW - 300)).$((NOW - 600))" yes
check "an unreadable cursor is a full pass from nothing" 0 "full 0" pass_mode "$NOW" "garbage" no
check "a cursor of another version is unreadable" 1 "" cursor_parse "v2.1.1"
check "a cursor whose full pass postdates it is unreadable" 1 "" cursor_parse "v1.5.9"
check "the cursor renders as v1.<start>.<full>" 0 "v1.10.4" cursor_render 10 4

# ---- PR nomination (pure) -----------------------------------------------------
SINCE=$((NOW - 600))
# Empty fields are `-`, as open_pr_records writes them.
RECORDS="$(printf '%s\n' \
  "1	$(iso $((NOW - 60)))	-	MERGEABLE	-	50" \
  "2	$(iso $((NOW - 9000)))	-	MERGEABLE	$(iso $((NOW - 30)))	51,52" \
  "3	$(iso $((NOW - 9000)))	scope:docs	CONFLICTING	-	-" \
  "4	$(iso $((NOW - 9000)))	blocker:conflict	MERGEABLE	-	-" \
  "5	$(iso $((NOW - 9000)))	blocker:conflict	CONFLICTING	-	-" \
  "6	$(iso $((NOW - 9000)))	-	UNKNOWN	-	-" \
  "7	$(iso $((NOW - 9000)))	-	MERGEABLE	$(iso $((NOW - 9000)))	53")"
nominated() { nominate_prs "$1" "$SINCE" <<<"$RECORDS" | paste -sd ' ' -; }
check "a full pass nominates every open PR" 0 "1 2 3 4 5 6 7" nominated full
check "incremental: updated, checked, conflict disagreements and unknown mergeability" 0 "1 2 3 4 6" nominated incremental
check_absent "incremental: a quiet PR whose labels agree is left alone" 0 "7" nominated incremental
check "the issues a nominated PR links come with it" 0 "50 51 52" \
  bash -c '. "$1"; linked_issues 1 2 3 <<<"$2" | paste -sd " " -' _ "$MAINTAIN" "$RECORDS"
check_absent "...and not those of a PR left alone" 0 "53" \
  bash -c '. "$1"; linked_issues 1 2 3 <<<"$2" | paste -sd " " -' _ "$MAINTAIN" "$RECORDS"

# ---- the rerun ask: one service per label event (pure) -----------------------
check "a label with no outcome is owed" 0 yes rerun_service_owed 100 ""
check "a label newer than the last outcome is owed" 0 yes rerun_service_owed 200 100
check "an outcome newer than the label is not owed — never retried" 0 no rerun_service_owed 100 200
check "no label event, nothing owed" 0 no rerun_service_owed "" 100

# ---- a full --repo pass -------------------------------------------------------
export STUB_PRS="$RECORDS"
out="$(maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "a pass with no cursor announces a full pass" 0 "maintain: pass full repo=o/r scope=repo" printf '%s' "$out"
check "...runs scope on every open PR" 0 "STEP scope" printf '%s' "$out"
check "...reconciles every open PR in one labels step" 0 "PR_NUMBERS=1 2 3 4 5 6 7" printf '%s' "$out"
check "...with push-raising merges and no hand dispatch" 0 "MERGE_RAISES_PUSH=yes POST_MERGE_WORKFLOW= RELEASE_WORKFLOW=" printf '%s' "$out"
check "...auto-merge off by default" 0 "AUTO_MERGE=off AUTO_MERGE_RELEASE=off" printf '%s' "$out"
check "...reconciles the whole issue board" 0 "STEP issues" printf '%s' "$out"
check_absent "...without narrowing the issues" 0 "ISSUE_NUMBERS=" printf '%s' "$out"
check "...and prints a cursor dating this full pass" 0 "maintain: cursor v1.$NOW.$NOW" printf '%s' "$out"
check "the cursor is the last line" 0 "maintain: cursor v1.$NOW.$NOW" bash -c 'tail -n 1 <<<"$1"' _ "$out"
check "a full pass reads the board from the default branch's labeler" 0 "CONFIG_REF=main" printf '%s' "$out"
check "auto_merge= and auto_merge_release= in labels.conf pass through" 0 "AUTO_MERGE=squash AUTO_MERGE_RELEASE=merge" \
  maintain --repo o/r --tree "$TMP/merging"
check "...and the provenance names labels.conf as their source" 0 "AUTO_MERGE_SOURCE=this repository's .github/labels.conf" \
  maintain --repo o/r --tree "$TMP/merging"
out="$(maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "the labels step grades both guards in the housekeeping caller, as the sweep's default does" 0 "" \
  grep -qE '^STEP labels .*SELF_GRADED=refs-not-closing release-label( |$)' <<<"$out"
check "--dry-run narrates every step's writes" 0 "DRY_RUN=1" maintain --repo o/r --tree "$TMP/crew" --dry-run

# ---- an incremental --repo pass -----------------------------------------------
CURSOR="v1.$((NOW - 240)).$((NOW - 1200))"
STUB_MOVED="$(printf '%s\n' "21	open	$(iso $((NOW - 100)))" "22	closed	$(iso $((NOW - 90000)))")"
export STUB_MOVED
export STUB_BLOCKED=$'30\n31'
export STUB_EPIC=40
out="$(maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
check "a fresh cursor runs an incremental pass" 0 "maintain: pass incremental" printf '%s' "$out"
check "...reconciling only the PRs that moved" 0 "PR_NUMBERS=1 2 3 4 6 " printf '%s' "$out"
check "...and the issues that moved, every blocked issue, every epic and the moved PRs' linked issues" 0 "ISSUE_NUMBERS=21 22 30 31 40 50 51 52" printf '%s' "$out"
check "...with the opened-issue rule for the issues opened since the last pass" 0 "OPENED_ISSUES=21 " printf '%s' "$out"
# An issue GitHub dates just before the last pass began — clock skew, or a
# create racing that pass's read — is inside the lookback, and is named
# opened again: the rule stands down on its own once it ran (its timeline
# shows needs-triage), so naming it twice is safe and naming it never is not.
MOVED_BEFORE="$(printf '%s\n' "23	open	$(iso $((NOW - 300)))")"
out="$(STUB_MOVED="$MOVED_BEFORE" maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
check "the second pass reconciles an issue opened before the last pass began" 0 "ISSUE_NUMBERS=23 " printf '%s' "$out"
check "...and names it opened, inside the lookback" 0 "OPENED_ISSUES=23 " printf '%s' "$out"
MOVED_OLD="$(printf '%s\n' "24	open	$(iso $((NOW - 2000)))")"
out="$(STUB_MOVED="$MOVED_OLD" maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
check "an issue created before the lookback is moved, not opened" 0 "OPENED_ISSUES= " printf '%s' "$out"
out="$(STUB_MOVED="$MOVED_BEFORE" maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
check "...keeping the last full pass in the new cursor" 0 "maintain: cursor v1.$NOW.$((NOW - 1200))" printf '%s' "$out"
out="$(maintain --repo o/r --tree "$TMP/crew-planned" --cursor "$CURSOR" 2>&1)"
check "planning=crew leaves epics out of the nomination" 0 "ISSUE_NUMBERS=21 22 30 31 " printf '%s' "$out"
check_absent "...and never reads the epic list" 0 "labels=epic" cat "$GH_LOG"
out="$(STUB_PRS="" STUB_MOVED="" STUB_BLOCKED="" STUB_EPIC="" maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
check "a quiet board skips the labels step" 0 "maintain: step labels skipped" printf '%s' "$out"
check "...and the issues step" 0 "maintain: step issues skipped" printf '%s' "$out"
check "...and still exits 0 with a cursor" 0 "maintain: cursor v1.$NOW." printf '%s' "$out"

# ---- failures: exit 1, the failed step named, the cursor held -----------------
out="$(STUB_FAIL_GRAPHQL=1 maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
rc=$?
check "an unreadable PR list exits 1" 0 "" test "$rc" -eq 1
check "...naming the failed read" 0 "maintain: step read failed" printf '%s' "$out"
check "...and handing back the old cursor, so nothing it missed falls out" 0 "maintain: cursor $CURSOR" printf '%s' "$out"
out="$(STUB_FAIL_BRANCH=1 maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
check "an unreadable default branch exits 1 and still prints the held cursor" 0 "maintain: cursor $CURSOR" printf '%s' "$out"
out="$(STUB_FAIL_BRANCH=1 maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "...or, with no cursor, one that makes the next pass full" 0 "maintain: cursor v1.$NOW.0" printf '%s' "$out"
out="$(STUB_FAIL_BRANCH=1 maintain --repo o/r --pr 3 --tree "$TMP/crew" 2>&1)"
check_absent "...but --pr prints no cursor" 0 "maintain: cursor" printf '%s' "$out"
out="$(STUB_FAIL_GRAPHQL=1 maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "with no cursor to hand back, the next pass is made full" 0 "maintain: cursor v1.$NOW.0" printf '%s' "$out"
out="$(STUB_STEP_RC=1 maintain --repo o/r --tree "$TMP/crew" 2>&1)"
rc=$?
check "a failing step exits 1" 0 "" test "$rc" -eq 1
check "...naming the step" 0 "maintain: step labels failed — exit 1" printf '%s' "$out"
check "...and the pass still runs to the end" 0 "maintain: step issues failed" printf '%s' "$out"
# A failed issues step holds the cursor: an opened issue whose check did not
# complete is named only by the window, so the window must not move past it.
out="$(STUB_FAIL_STEP=issues maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
rc=$?
check "a failed issues step exits 1" 0 "" test "$rc" -eq 1
check "...and hands back the old cursor, so its opened issues are named again" 0 "maintain: cursor $CURSOR" printf '%s' "$out"
out="$(STUB_FAIL_STEP=labels maintain --repo o/r --tree "$TMP/crew" --cursor "$CURSOR" 2>&1)"
rc=$?
check "a failed labels step exits 1" 0 "" test "$rc" -eq 1
check "...but advances the cursor: the hourly full pass nominates every PR again" 0 "maintain: cursor v1.$NOW.$((NOW - 1200))" printf '%s' "$out"

# ---- one item -------------------------------------------------------------------
out="$(STUB_ITEM=$'open\tscope:docs' maintain --repo o/r --pr 7 --tree "$TMP/crew" 2>&1)"
check "--pr reconciles that PR alone" 0 "PR_NUMBERS=7 " printf '%s' "$out"
check "...announces its scope" 0 "maintain: pass incremental repo=o/r scope=pr:7" printf '%s' "$out"
check_absent "...prints no cursor" 0 "maintain: cursor" printf '%s' "$out"
check_absent "...and leaves the issues alone" 0 "STEP issues" printf '%s' "$out"
check "--pr on an issue is a usage error" 2 "use --issue" env STUB_ITEM=NOT-A-PR bash -c '
  . "$1"; shift; run_step() { :; }; main "$@"' _ "$MAINTAIN" --repo o/r --pr 7 --tree "$TMP/crew"
check "--pr on a closed PR does nothing and exits 0" 0 "#7 is closed — nothing to do" \
  env STUB_ITEM=$'closed\t' bash "$MAINTAIN" --repo o/r --pr 7 --tree "$TMP/crew"
out="$(STUB_ITEM=issue maintain --repo o/r --issue 9 --tree "$TMP/crew" 2>&1)"
check "--issue reconciles that issue alone" 0 "ISSUE_NUMBERS=9" printf '%s' "$out"
check_absent "...and no PR" 0 "STEP labels" printf '%s' "$out"
check "--issue on a PR is a usage error" 2 "use --pr" env STUB_ITEM=pr bash "$MAINTAIN" --repo o/r --issue 9 --tree "$TMP/crew"

# ---- rerun asks ---------------------------------------------------------------
# The comment author filter runs as gh would run it: through gojq when there
# is one (ci.yml installs it and sets CEREMONY_REQUIRE_GOJQ; the gojq rows
# at the end fail there if it is missing), else jq.
STUB_JQ="${CEREMONY_GOJQ:-$(command -v gojq || command -v jq)}"
export STUB_JQ
REC_RERUN="$(printf '%s\n' "8	$(iso $((NOW - 60)))	rerun-owed	MERGEABLE	-	-")"
comment() { # $1 = author, $2 = created epoch, $3 = body, $4 = user type (User)
  jq -n --arg u "$1" --arg t "$(iso "$2")" --arg b "$3" --arg k "${4:-User}" \
    '{user: {login: $u, type: $k}, created_at: $t, body: $b}'
}
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="$(iso $((NOW - 60)))	fleet-builder" STUB_COMMENTS="[]" \
  maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "an unanswered rerun-owed is serviced, as the login that set it" 0 "PR_NUMBER=8 ACTOR=fleet-builder EVENT_LABEL=rerun-owed" printf '%s' "$out"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="$(iso $((NOW - 600)))	fleet-builder" \
  STUB_COMMENTS="[$(comment maintain-bot $((NOW - 300)) '🚫 rerun refused at head abc')]" \
  maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "a rerun-owed this login already answered is not serviced again" 0 "#8: rerun-owed already answered" printf '%s' "$out"
check_absent "...no rerun step runs" 0 "ACTOR=fleet-builder" printf '%s' "$out"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="$(iso $((NOW - 600)))	fleet-builder" \
  STUB_COMMENTS="[$(comment drive-by $((NOW - 300)) '🚫 rerun refused at head abc')]" \
  maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "a refusal marker typed by anyone else does not suppress the rerun" 0 "PR_NUMBER=8 ACTOR=fleet-builder" printf '%s' "$out"
# An App writes as `<slug>[bot]`. A CEREMONY_ACTOR given either way must
# match it, or every ask stays owed: the refusal posted each tick bumps the
# PR, which re-nominates it, which posts again — forever.
answered_by() { # $1 = CEREMONY_ACTOR, $2 = comment author, $3 = author type → pass output
  CEREMONY_ACTOR="$1" STUB_PRS="$REC_RERUN" STUB_TIMELINE="$(iso $((NOW - 600)))	fleet-builder" \
    STUB_COMMENTS="[$(comment "$2" $((NOW - 300)) '🚫 rerun refused at head abc' "$3")]" \
    maintain --repo o/r --tree "$TMP/crew" 2>&1
}
check "CEREMONY_ACTOR without [bot] matches the App's <slug>[bot] comments" 0 "#8: rerun-owed already answered" \
  answered_by crew-app 'crew-app[bot]' Bot
check "CEREMONY_ACTOR with [bot] matches them too" 0 "#8: rerun-owed already answered" \
  answered_by 'crew-app[bot]' 'crew-app[bot]' Bot
check "...and a user token's own comments when given the bare login" 0 "#8: rerun-owed already answered" \
  answered_by pat-user pat-user User
check "an outcome github-actions[bot] posted before the move to crew counts" 0 "#8: rerun-owed already answered" \
  answered_by crew-app 'github-actions[bot]' Bot
check "a user whose login merely ends like the driver's does not count" 0 "PR_NUMBER=8 ACTOR=fleet-builder" \
  answered_by crew-app 'crew-app-fan' User
check "with the suffix given, a user holding the bare name does not count" 0 "PR_NUMBER=8 ACTOR=fleet-builder" \
  answered_by 'crew-app[bot]' crew-app User
# GitHub logins are case-insensitive: a CEREMONY_ACTOR in another case must
# still match its own comments, or the refusal loop comes back.
check "a mis-cased CEREMONY_ACTOR matches its user token's comments" 0 "#8: rerun-owed already answered" \
  answered_by Pat-User pat-user User
check "...and the App's <slug>[bot] comments, in either case" 0 "#8: rerun-owed already answered" \
  answered_by Crew-App 'crew-app[BOT]' User
check "a mis-cased actor given with [bot] still refuses a user holding the bare name" 0 "PR_NUMBER=8 ACTOR=fleet-builder" \
  answered_by 'Crew-App[bot]' crew-app User
out="$(env -u CEREMONY_ACTOR STUB_USER=pat-user STUB_PRS="$REC_RERUN" STUB_TIMELINE="$(iso $((NOW - 600)))	fleet-builder" \
  STUB_COMMENTS="[$(comment pat-user $((NOW - 300)) '🔁 rerun started at head abc')]" \
  bash -c '. "$1"; shift; run_step() { printf "STEP %s %s\n" "$1" "$*"; }; main "$@"' _ "$MAINTAIN" --repo o/r --tree "$TMP/crew" 2>&1)"
check "without CEREMONY_ACTOR a user token's own login is asked of GitHub" 0 "#8: rerun-owed already answered" printf '%s' "$out"
out="$(env -u CEREMONY_ACTOR STUB_PRS="$REC_RERUN" STUB_TIMELINE="$(iso $((NOW - 600)))	fleet-builder" \
  bash -c '. "$1"; shift; run_step() { printf "STEP %s %s\n" "$1" "$*"; }; main "$@"' _ "$MAINTAIN" --repo o/r --tree "$TMP/crew" 2>&1)"
check "an App token with no CEREMONY_ACTOR services nothing and says why" 0 "set CEREMONY_ACTOR" printf '%s' "$out"
check "...as a failed step" 0 "maintain: step rerun failed" printf '%s' "$out"

# ---- one invocation per repository at a time ------------------------------------
LOCK="$TMP/held.lock"
: >"$GH_LOG"
check "a held lock makes a second invocation wait, then exit 4" 4 "another invocation held $LOCK" \
  bash -c 'exec 9>>"$2"; flock 9; . "$1"; run_step() { :; }; main --repo o/r --tree "$3" --lock "$2" --lock-wait 0' _ "$MAINTAIN" "$LOCK" "$TMP/crew"
check "...touching nothing on GitHub" 0 "" test ! -s "$GH_LOG"
check "a free lock is taken and the pass runs" 0 "maintain: cursor" maintain --repo o/r --tree "$TMP/crew" --lock "$LOCK" --lock-wait 0
check "the default lock is one file per repository, under the state directory" 0 "$TMP/state/ceremony/maintain.o.r.lock" \
  bash -c '. "$1"; default_lock_path o/r' _ "$MAINTAIN"
maintain --repo o/r --tree "$TMP/crew" >/dev/null 2>&1
check "...and a default pass creates its directory and takes it" 0 "" test -e "$TMP/state/ceremony/maintain.o.r.lock"
check "the repository's spelling does not change the lock" 0 "$TMP/state/ceremony/maintain.heavy-duty.ceremony.lock" \
  bash -c '. "$1"; default_lock_path Heavy-Duty/Ceremony' _ "$MAINTAIN"
check "nor does the session: XDG_RUNTIME_DIR is not read" 0 "$TMP/state/ceremony/maintain.o.r.lock" \
  env XDG_RUNTIME_DIR="$TMP/session-9" bash -c '. "$1"; default_lock_path o/r' _ "$MAINTAIN"
check "with no XDG_STATE_HOME, it is HOME's .local/state" 0 "$TMP/home/.local/state/ceremony/maintain.o.r.lock" \
  env -u XDG_STATE_HOME HOME="$TMP/home" bash -c '. "$1"; default_lock_path o/r' _ "$MAINTAIN"
check "driver=actions exits 3 before taking any lock" 3 "" \
  bash -c 'exec 9>>"$2"; flock 9; . "$1"; main --repo o/r --tree "$3" --lock "$2" --lock-wait 0' _ "$MAINTAIN" "$LOCK" "$TMP/actions"

# ---- the release guard's check run ---------------------------------------------
GUARD="$TMP/release-label.sh"
: >"$GUARD"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_STEP_RC=0 maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "where the guard ships, its verdict is posted as a check run" 0 "check-runs" cat "$GH_LOG"
check "...the body being the guard's own output, for that PR" 0 '"head_sha":"sha8"' cat "$GH_LOG.posted"
check "...run with --repo, --pr and --format json" 0 "--repo o/r --pr 8 --format json" cat "$GH_LOG.posted"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_STEP_RC=2 maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "a guard with no verdict posts nothing" 0 "gave no verdict (exit 2) — nothing posted" printf '%s' "$out"
# The guard posts BEFORE labels grades and merges: under driver=crew it runs
# nowhere else, so a labels step first would grade the last pass's verdict —
# a PR whose `release` was just removed would merge on its stale success.
order() { grep -E '^(STEP release-label|POST check-runs|STEP labels)$' "$GH_LOG.order" | paste -sd '|' -; }
STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" maintain --repo o/r --tree "$TMP/crew" >/dev/null 2>&1
check "--repo: the guard runs and posts before the labels step" 0 "STEP release-label|POST check-runs|STEP labels" order
STUB_ITEM=$'open\t' STUB_GUARD="$GUARD" maintain --repo o/r --pr 8 --tree "$TMP/crew" >/dev/null 2>&1
check "--pr: the guard runs and posts before the labels step" 0 "STEP release-label|POST check-runs|STEP labels" order
# With a fresh verdict the repository's merge policy applies unchanged.
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "a fresh verdict: labels runs with the repository's merge policy" 0 "" \
  grep -qE '^STEP labels .*PR_NUMBERS=8 .*AUTO_MERGE=squash AUTO_MERGE_RELEASE=merge ' <<<"$out"
# No fresh verdict (the guard answered nothing, or its check did not post):
# the same head may still carry the last pass's success, so the PR is swept
# with auto-merge off and merges on a later pass.
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_GUARD_RC=2 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "no verdict this pass: the PR is swept with auto-merge off" 0 "" \
  grep -qE '^STEP labels .*PR_NUMBERS=8 .*AUTO_MERGE=off AUTO_MERGE_RELEASE=off ' <<<"$out"
check_absent "...never under the merge policy" 0 "AUTO_MERGE=squash" printf '%s' "$out"
check "...and says why" 0 "no green release-label verdict for #8" printf '%s' "$out"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_POST_RC=1 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "a verdict that did not post holds auto-merge too" 0 "" \
  grep -qE '^STEP labels .*PR_NUMBERS=8 .*AUTO_MERGE=off AUTO_MERGE_RELEASE=off ' <<<"$out"
out="$(STUB_ITEM=$'open\t' STUB_GUARD="$GUARD" STUB_POST_RC=1 maintain --repo o/r --pr 9 --tree "$TMP/merging" 2>&1)"
check "--pr: a held verdict holds auto-merge on that path too" 0 "" \
  grep -qE '^STEP labels .*PR_NUMBERS=9 .*AUTO_MERGE=off ' <<<"$out"
# This pass's failing verdict blocks the merge in the same pass: the check
# run it posts is the newest release-label entry at the head, so the rollup
# labels grades reads is red — the stale success beneath it is collapsed
# away, and the App check, in no workflow, is never excluded as the label
# machinery's own.
appcheck() { jq -n --arg o "$1" --arg t "$2" '{__typename:"CheckRun", workflowName:"", name:"release-label", conclusion:$o, completedAt:$t}'; }
check "a failing verdict posted this pass reads red over the last pass's success" 0 "FAILURE" \
  bash -c '. "$1"; SELF_WORKFLOW=housekeeping SELF_GRADED="refs-not-closing release-label" checks_state' _ "$ROOT/lib/checks.sh" \
  <<<"$(jq -n --argjson a "$(appcheck SUCCESS "$(iso $((NOW - 600)))")" --argjson b "$(appcheck FAILURE "$(iso "$NOW")")" '{statusCheckRollup: [$a, $b]}')"
check "...and the stale success alone would have read green, which is the race this order closes" 0 "SUCCESS" \
  bash -c '. "$1"; SELF_WORKFLOW=housekeeping SELF_GRADED="refs-not-closing release-label" checks_state' _ "$ROOT/lib/checks.sh" \
  <<<"$(jq -n --argjson a "$(appcheck SUCCESS "$(iso $((NOW - 600)))")" '{statusCheckRollup: [$a]}')"

# What the guard judged travels to labels, which refuses a merge that no
# longer matches it (labels-reconcile's own rows pin the refusal).
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "a green verdict passes labels the release state and head it judged" 0 "" \
  grep -qE '^STEP labels .*AUTO_MERGE=squash .*RELEASE_JUDGED=8:no:sha8( |$)' <<<"$out"
# The judged state is the guard's own read (its external_id), never this
# command's earlier one: a label added before the guard read and removed
# after it is judged `yes`, and labels then refuses the `no` it finds.
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_JUDGED=release=yes maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "the judged release state is the one the guard's verdict names" 0 "" \
  grep -qE '^STEP labels .*RELEASE_JUDGED=8:yes:sha8( |$)' <<<"$out"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_JUDGED="" maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "a verdict naming no judged state (an older guard) is held" 0 "the verdict names no judged release state" printf '%s' "$out"
check "...with auto-merge off" 0 "" grep -qE '^STEP labels .*PR_NUMBERS=8 .*AUTO_MERGE=off ' <<<"$out"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_GUARD_RC=1 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "a failure verdict is posted" 0 '"head_sha":"sha8"' cat "$GH_LOG.posted"
check "...and held: a lagging rollup read never merges it on the last success" 0 "" \
  grep -qE '^STEP labels .*PR_NUMBERS=8 .*AUTO_MERGE=off AUTO_MERGE_RELEASE=off ' <<<"$out"
check_absent "...judged as nothing labels may merge on" 0 "RELEASE_JUDGED=8:" printf '%s' "$out"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_VERDICT_HEAD=sha9 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "a verdict at another head than the one read is held" 0 "the head moved while the guard judged it" printf '%s' "$out"
# No verdict: the head goes PENDING, so the maintainer's merge-approved waits
# too (branch protection requires release-label); auto-merge is held as well.
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_GUARD_RC=2 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "no verdict: an in_progress release-label run is posted at the head" 0 "" \
  grep -qF '"head_sha":"sha8","status":"in_progress"' <(jq -c '{name, head_sha, status}' "$GH_LOG.posted")
check "...named release-label, the required check" 0 '"name":"release-label"' jq -c '{name}' "$GH_LOG.posted"
check "...and says so" 0 "#8: release-label marked pending at sha8" printf '%s' "$out"
# What the newest release-label run at the head is decides whether pending
# goes on — read through the real max_by in the command's own --jq.
hrun() { jq -nc --arg s "$1" --arg c "$2" --arg t "$3" '{status: $s, conclusion: (if $c == "" then null else $c end), started_at: $t}'; }
runs() { printf '{"check_runs":[%s]}' "$(IFS=,; printf '%s' "$*")"; }
no_verdict() { STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_GUARD_RC=2 STUB_HEAD_RUNS="$1" maintain --repo o/r --tree "$TMP/merging" 2>&1; }
out="$(no_verdict "$(runs "$(hrun completed success 2027-01-01T00:00:00Z)" "$(hrun in_progress "" 2027-01-01T00:05:00Z)")")"
check "a head already pending (newest run in progress) is not posted again" 0 "#8: release-label already pending at sha8" printf '%s' "$out"
check "...so nothing is posted" 0 "" test ! -s "$GH_LOG.posted"
out="$(no_verdict "$(runs "$(hrun completed success 2027-01-01T00:00:00Z)" "$(hrun completed failure 2027-01-01T00:05:00Z)")")"
check "a failure as the newest run is never masked by a pending one" 0 "release-label at sha8 is completed failure — left standing" printf '%s' "$out"
check "...nothing is posted" 0 "" test ! -s "$GH_LOG.posted"
check "...and auto-merge is still held" 0 "" grep -qE '^STEP labels .*PR_NUMBERS=8 .*AUTO_MERGE=off ' <<<"$out"
out="$(no_verdict "$(runs "$(hrun completed success 2027-01-01T00:05:00Z)" "$(hrun completed failure 2027-01-01T00:00:00Z)")")"
check "an older failure under a newer success: the stale success gets the pending run" 0 '"status":"in_progress"' jq -c '{status}' "$GH_LOG.posted"
out="$(no_verdict "$(runs "$(hrun completed neutral 2027-01-01T00:05:00Z)")")"
check "a neutral newest run counts as green: pending posted" 0 '"status":"in_progress"' jq -c '{status}' "$GH_LOG.posted"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_GUARD_RC=2 STUB_FAIL_RUNS=1 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "unreadable runs at the head post nothing, never guessing it green" 0 "release-label runs at sha8 unreadable" printf '%s' "$out"
check "...nothing is posted" 0 "" test ! -s "$GH_LOG.posted"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_GUARD_RC=2 STUB_FAIL_PULL=1 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "an unreadable head posts no pending run" 0 "#8: head unreadable — no pending release-label posted; auto-merge held" printf '%s' "$out"
check "...and still holds auto-merge" 0 "" \
  grep -qE '^STEP labels .*PR_NUMBERS=8 .*AUTO_MERGE=off ' <<<"$out"
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_POST_RC=1 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "a verdict that did not post also tries the pending run" 0 '"status":"in_progress"' jq -c '{status}' "$GH_LOG.posted"
# Fresh and held in one --repo pass: #8 gets a green verdict, #9 none.
REC_TWO="$(printf '%s\n' "8	$(iso $((NOW - 60)))	-	MERGEABLE	-	-" "9	$(iso $((NOW - 60)))	-	MERGEABLE	-	-")"
out="$(STUB_PRS="$REC_TWO" STUB_TIMELINE="" STUB_GUARD="$GUARD" STUB_NOVERDICT_PR=9 maintain --repo o/r --tree "$TMP/merging" 2>&1)"
check "one pass, two PRs: the green one is swept under the merge policy" 0 "" \
  grep -qE '^STEP labels .*PR_NUMBERS=8 .*AUTO_MERGE=squash AUTO_MERGE_RELEASE=merge .*RELEASE_JUDGED=8:no:sha8( |$)' <<<"$out"
check "...the held one alone with auto-merge off" 0 "" \
  grep -qE '^STEP labels .*PR_NUMBERS=9 .*AUTO_MERGE=off AUTO_MERGE_RELEASE=off ' <<<"$out"
check "...its head marked pending" 0 "#9: release-label marked pending at sha8" printf '%s' "$out"
check "...and the two labels runs are the only ones" 0 "2" bash -c 'grep -c "^STEP labels " <<<"$1"' _ "$out"
# The next verdict supersedes the pending run: it is a newer run of the same
# name, and the rollup keeps the newest per name. The pending run's start
# also re-nominates the PR on the next incremental pass.
pend() { jq -n --arg t "$1" '{__typename:"CheckRun", workflowName:"", name:"release-label", status:"IN_PROGRESS", conclusion:null, startedAt:$t, completedAt:null}'; }
check "a pending release-label reads PENDING: nothing merges on it" 0 "PENDING" \
  bash -c '. "$1"; SELF_WORKFLOW=housekeeping SELF_GRADED="refs-not-closing release-label" checks_state' _ "$ROOT/lib/checks.sh" \
  <<<"$(jq -n --argjson a "$(appcheck SUCCESS "$(iso $((NOW - 600)))")" --argjson b "$(pend "$(iso $((NOW - 300)))")" '{statusCheckRollup: [$a, $b]}')"
check "the next pass's verdict supersedes the pending run" 0 "SUCCESS" \
  bash -c '. "$1"; SELF_WORKFLOW=housekeeping SELF_GRADED="refs-not-closing release-label" checks_state' _ "$ROOT/lib/checks.sh" \
  <<<"$(jq -n --argjson a "$(pend "$(iso $((NOW - 300)))")" --argjson b "$(appcheck SUCCESS "$(iso "$NOW")")" '{statusCheckRollup: [$a, $b]}')"
check "the pending run's start time is the PR's newest check, so it is re-nominated" 0 "$(iso $((NOW - 300)))" \
  bash -c 'jq -r "$1" <<<"$2" | cut -f5' _ "$OPEN_PR_FILTER" \
  "$(jq -n --argjson c "$(pend "$(iso $((NOW - 300)))")" '{data:{repository:{pullRequests:{nodes:[{number:8, commits:{nodes:[{commit:{statusCheckRollup:{contexts:{nodes:[$c]}}}}]}}]}}}}')"

# A pinned ceremony older than the guard has no actions/release-label: the
# step is skipped, silently.
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" STUB_GUARD="$TMP/no-such-guard.sh" maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check_absent "a ceremony without the guard skips the step" 0 "STEP release-label" printf '%s' "$out"
check_absent "...and says nothing of it" 0 "step release-label" printf '%s' "$out"
# This ceremony ships the guard, so a default pass runs it.
out="$(STUB_PRS="$REC_RERUN" STUB_TIMELINE="" maintain --repo o/r --tree "$TMP/crew" 2>&1)"
check "this ceremony carries the guard: a default pass runs it" 0 "maintain: step release-label ok" printf '%s' "$out"

# ---- the open-PR filter, through a real gojq -----------------------------------
# gh runs --jq through gojq, whose regexes are RE2: a lookbehind there fails
# every pass that meets a body with `Refs #N`. The stub above never runs the
# filter, so these rows feed one GraphQL page through gojq itself — and
# through jq, which the stub's own --jq handling uses. ci.yml installs gojq
# and sets CEREMONY_REQUIRE_GOJQ, so a skip there is a failure.
PR_PAGE='{"data":{"repository":{"pullRequests":{"nodes":[
  {"number":10,"updatedAt":"2027-01-01T00:00:00Z","mergeable":"MERGEABLE",
   "body":"Does a thing.\nRefs #41, #42 and owner/repo#99 (#7)\nnot refs here #5",
   "labels":{"nodes":[{"name":"scope:docs"},{"name":"ready"}]},
   "closingIssuesReferences":{"nodes":[{"number":40}]},
   "commits":{"nodes":[{"commit":{"statusCheckRollup":{"contexts":{"nodes":[
     {"__typename":"CheckRun","startedAt":"2027-01-01T00:01:00Z","completedAt":"2027-01-01T00:02:00Z"},
     {"__typename":"StatusContext","createdAt":"2027-01-01T00:03:00Z"}]}}}}]}},
  {"number":11,"updatedAt":"2027-01-02T00:00:00Z","mergeable":null,"body":null,
   "labels":{"nodes":[]},"closingIssuesReferences":{"nodes":[]},
   "commits":{"nodes":[{"commit":{"statusCheckRollup":null}}]}},
  {"number":12,"updatedAt":"2027-01-03T00:00:00Z","mergeable":"CONFLICTING",
   "body":"REFS: #8,#9; later #6\nxrefs #77","labels":{"nodes":[]},
   "closingIssuesReferences":{"nodes":[]},"commits":{"nodes":[]}}],
  "pageInfo":{"hasNextPage":false,"endCursor":null}}}}}'
PR_ROWS="$(printf '%s\n' \
  "10	2027-01-01T00:00:00Z	scope:docs,ready	MERGEABLE	2027-01-01T00:03:00Z	40,41,42" \
  "11	2027-01-02T00:00:00Z	-	UNKNOWN	-	-" \
  "12	2027-01-03T00:00:00Z	-	CONFLICTING	-	8,9")"
# filter_rows ENGINE → diff of the engine's rows against PR_ROWS (empty = same)
filter_rows() { diff <("$1" -r "$OPEN_PR_FILTER" <<<"$PR_PAGE") <(printf '%s\n' "$PR_ROWS"); }
GOJQ="${CEREMONY_GOJQ:-$(command -v gojq || true)}"
if [ -n "$GOJQ" ]; then
  check "gojq (gh's --jq engine) runs the open-PR filter to the expected rows" 0 "" filter_rows "$GOJQ"
  check "gojq: a body with Refs #N does not fail the read" 0 "" \
    bash -c '"$1" -r "$2" <<<"{\"data\":{\"repository\":{\"pullRequests\":{\"nodes\":[{\"number\":1,\"body\":\"Refs #3\"}]}}}}" >/dev/null' \
    _ "$GOJQ" "$OPEN_PR_FILTER"
elif [ -n "${CEREMONY_REQUIRE_GOJQ:-}" ]; then
  echo "FAIL: CEREMONY_REQUIRE_GOJQ is set but gojq is missing — the open-PR filter cases did not run"
  FAIL=$((FAIL + 1))
else
  echo "SKIP: gojq not found — the open-PR filter did not run through gh's engine"
fi
check "jq runs the open-PR filter to the same rows" 0 "" filter_rows jq

summary
