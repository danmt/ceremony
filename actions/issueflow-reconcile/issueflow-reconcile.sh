#!/usr/bin/env bash
# shellcheck disable=SC2016 # backticks in comment bodies are Markdown literals
if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
else
  set -u
fi

# The issue-flow half of the labels state machine. Decisions are pure strings;
# API calls live below the divider so fixture tests can exercise every branch.

ISSUEFLOW_NOW="${ISSUEFLOW_NOW:-$(date -u +%s)}"
ISSUEFLOW_STALE_HOURS="${ISSUEFLOW_STALE_HOURS:-48}"
[[ "$ISSUEFLOW_NOW" =~ ^[0-9]+$ ]] || {
  echo "issueflow: ISSUEFLOW_NOW must be UTC epoch seconds" >&2
  if [ "${BASH_SOURCE[0]}" = "$0" ]; then exit 1; else return 1; fi
}
[[ "$ISSUEFLOW_STALE_HOURS" =~ ^[0-9]+$ ]] || {
  echo "issueflow: ISSUEFLOW_STALE_HOURS must be a non-negative integer" >&2
  if [ "${BASH_SOURCE[0]}" = "$0" ]; then exit 1; else return 1; fi
}
NOW="$ISSUEFLOW_NOW"
STALE_AFTER=$((ISSUEFLOW_STALE_HOURS * 3600))
QUEUE_LABELS=(ready claimed blocked)
BUILDER_LABEL_AVAILABLE="${BUILDER_LABEL_AVAILABLE:-false}"
TRIAGE_ACTORS=()
# The operator nudge's addressee. This is the same human identity the PR-side
# reconciler defaults to: the label names who owns the work, and a nudge that
# addresses triage would move the obligation to the wrong role (#491).
OPERATOR="${HUMAN_REVIEWER:-danmt}"
# Four issues in one blocker chain can occupy only one builder at a time and
# therefore provably under-employ this fleet's two builders (#426 D2).
GRAPH_DEEP_THRESHOLD=4
# Three issues in one blocker chain whose head cannot move is already harmful,
# which is a DIFFERENT question from the one above and therefore a different
# number (#440 D1). `deep` asks whether a chain serializes the fleet; `stalled`
# asks whether a chain is parked behind a head nothing can advance, and one
# stuck head with two issues queued on it is the shape incubator#204 held for
# days.
# The two constants must never be spelled in terms of each other: writing
# this as GRAPH_DEEP_THRESHOLD - 1 would make one operator's answer to the
# staffing question silently move the stall tripwire.
GRAPH_STALLED_THRESHOLD=3

# The needs-ruling invariants (#52) — one implementation for both surfaces.
# shellcheck source=lib/ruling.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib/ruling.sh"
# The attention target invariants (#232) — diagnosis only, both surfaces.
# shellcheck source=lib/attention.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib/attention.sh"
# The guarded read and its reason line (#101, #247) — one implementation for
# both surfaces.
# shellcheck source=lib/read.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib/read.sh"
# The workflow whose runs checks_state must never grade — its own (#208).
# Set here for the same reason labels-reconcile sets it: the lib defaults
# nothing, so each caller names ITSELF, and this sweep's own displaced runs
# never become a red head it then reports (#440 D2).
SELF_WORKFLOW="${SELF_WORKFLOW:-${GITHUB_WORKFLOW:-}}"
# The rollup classifier (#136, #139, #208) — the fleet's definition of red at
# a head, and the instrument the stalled-head tripwire grades with rather
# than GraphQL's one-enum rollup state, which carries none of its three
# repairs (#440 D2).
# shellcheck source=lib/checks.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib/checks.sh"
# planning= in labels.conf (#652), read by main through the shared reader.
# shellcheck source=lib/driver.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib/driver.sh"
# Who holds the plan: ceremony (the default) or crew, which turns the epic
# sweep and its nudges off. Initialized for the pure fixtures, which never
# reach main.
PLANNING="${PLANNING:-ceremony}"

# The status a per-issue subshell exits with when it walked away from an
# unreadable fact (#247 D4). Distinguished from every other non-zero status so
# a deliberate skip is counted rather than reported as a crash — and so the
# existing crash handler still names a genuine one.
ISSUEFLOW_SKIP=3
# The status a per-issue subshell exits with when its pass ran to the end and
# a staged board write did not land (#519 D3). A third distinguished status
# and not a reuse of either neighbour: a skip touched nothing, a crash never
# reached the commit, and this one applied some of its effects and lost
# others. #247 D4 made the skip and crash lines byte-identical-but-separate on
# purpose, and folding a third condition into either would hide it behind one
# of them (#519 D2).
#
# 4 is also one of `gh`'s own exit codes (an auth error), and reconcile_issue
# propagates a crashing command's status with `|| exit $?` — so a `gh` that
# dies with 4 outside the commit would be counted here as a lost write. That
# collision is the shape ISSUEFLOW_SKIP has carried since #247 D4 and is
# accepted for the same reason, but it is legible rather than silent: a real
# loss always emits its `N of M board writes did not land` line before
# returning this status, so a 4 arriving with no such line under it is the
# tell that it came from a crash and not from the commit.
ISSUEFLOW_WRITE_FAILED=4
# Set by reconcile_issue_pass, read once by main for the D6 tail.
SKIPPED_COUNT=0
SKIPPED_ISSUES=""
# The same, for the passes that lost a write (#519 D2). Separate counters
# because the two facts are independent: an issue is skipped OR lossy, never
# both, and a reader needs to tell a board that could not be read from one
# that could not be written.
LOST_COUNT=0
LOST_ISSUES=""

# A per-issue pass DERIVES NOTHING IT HAS NOT COMMITTED, and commits only at
# the end. Inside reconcile_issue_pass's subshell, `run` and `log` do not
# act — they append here, and commit_staged_effects replays them in order
# once the pass has completed. Everywhere else (the arrival path, the sweep's
# own lines) they act immediately, as they always did.
#
# The guarantee has two halves, and they are not the same guarantee:
#
#   BEFORE the commit, the pass is all-or-nothing (#247 D1). Every read,
#   every skip, every crash happens with the buffer unplayed, so ending the
#   pass at any of them discards it whole and the board is untouched.
#
#   AT the commit, the pass may land PARTIALLY (#519 D4). Writes apply in
#   staging order; one that fails neither stops the loop nor rolls back the
#   ones before it, because several of these effects have no inverse and a
#   rollback turns one silent loss into two. What #519 requires is not that
#   this be prevented but that it be DISCLOSED: the failing act is named
#   where it would have landed, counted per issue, and counted again in the
#   run's tail.
#
# So "atomic" is the wrong word for the whole pass and the right one for
# everything up to commit_staged_effects. A change here owes the first half
# absolutely; the second half it owes the report.
#
# This is the ordering invariant itself, not a fix for the two sites that
# happened to violate it: a mutation reached before a later guarded read is
# what let a pass remove `stale`, or mint `needs-triage`, and THEN report the
# issue as skipped — the sweep saying it touched nothing while a write had
# landed, which is the same false-report class #247 exists to close. Stated
# per site it would hold until the next composition; stated here it holds for
# compositions nobody has written yet, because reconcile_issue has no way to
# mutate directly.
#
# Reads are deliberately NOT staged. They may happen anywhere in the pass,
# because nothing lands until the end.
STAGING=false
STAGED_EFFECTS=()

emit() { printf 'issueflow: %s\n' "$*"; }
apply() { if [ -n "${DRY_RUN:-}" ]; then emit "DRY_RUN: $*"; else "$@"; fi; }

stage() { # $1 = LOG|WRITE, rest = the effect's argv, kept exact by the count
  STAGED_EFFECTS+=("$#" "$@")
}

log() { if [ "$STAGING" = true ]; then stage LOG "$@"; else emit "$@"; fi; }
run() { if [ "$STAGING" = true ]; then stage WRITE "$@"; else apply "$@"; fi; }

staged_write_act() { # the failed write's argv → the one bounded line naming it
  # The act, and never the payload (#519 D5). Every staged write on this
  # surface is `gh issue edit` or `gh issue comment`, and the only argument
  # carrying a payload is `--body`, whose value is multi-line Markdown — a
  # nudge, a warning, a whole reclaim notice. Echoing it into a run log would
  # bury the diagnostic inside the comment it failed to post, so the argv is
  # cut at `--body` and nothing after it is rendered. What survives is the
  # command, the issue, the repo and the label flags: which write was lost,
  # which is the question a reader of the log has.
  #
  # Cut at the option and not at "anything that looks long", because the
  # bound has to hold for a payload that happens to be short. The length cap
  # after it is the belt: a label name is not supposed to be enormous, and a
  # diagnostic line is not the place to discover that it was.
  local out='' word
  for word in "$@"; do
    [ "$word" = --body ] && break
    out="${out:+$out }$word"
  done
  out="${out//$'\n'/ }"
  if [ "${#out}" -gt 200 ]; then printf '%.200s…\n' "$out"; else printf '%s\n' "$out"; fi
}

commit_staged_effects() { # $1 = the issue this pass is for
  # In staging order, so a completed pass's log and writes read exactly as
  # they did when each acted at its own call site. The `>/dev/null` is the one
  # every `run` call site already applies: a redirection cannot travel with
  # the argv, so it is applied here instead — uniformly, because on this
  # surface every staged write has it.
  #
  # Each applied write's status is TESTED (#519 D3). It used to be discarded,
  # and the last statement was the index bump, so the function returned 0
  # whatever happened inside it — and since the call site tests the subshell's
  # status with `||`, a lost board write reached neither the skip counter nor
  # the crash line. The only trace it left was the failing command's own
  # stderr, under a `success` and a `reconciled.`
  #
  # A failure does NOT stop the loop and nothing is rolled back (#519 D4).
  # Several of these effects have no inverse — un-posting `ensure_comment`'s
  # comment is a second write that can fail in turn — so a rollback converts
  # one silent loss into two; and one failing act must not silently cancel the
  # unrelated ones staged after it. What changes is that the pass says so.
  local i=0 argc failed=0 writes=0
  STAGING=false
  while [ "$i" -lt "${#STAGED_EFFECTS[@]}" ]; do
    argc="${STAGED_EFFECTS[i]}"
    if [ "${STAGED_EFFECTS[i + 1]}" = LOG ]; then
      emit "${STAGED_EFFECTS[@]:i + 2:argc - 1}"
    else
      writes=$((writes + 1))
      if ! apply "${STAGED_EFFECTS[@]:i + 2:argc - 1}" >/dev/null; then
        failed=$((failed + 1))
        # In staging order like everything else, so the lost write is named
        # where it would have landed rather than collected at the bottom.
        emit "#$1: board write failed — $(staged_write_act "${STAGED_EFFECTS[@]:i + 2:argc - 1}")"
      fi
    fi
    i=$((i + 1 + argc))
  done
  STAGED_EFFECTS=()
  [ "$failed" -eq 0 ] || {
    emit "#$1: $failed of $writes board writes did not land; the rest were applied"
    return "$ISSUEFLOW_WRITE_FAILED"
  }
}

skip_issue() { # $1 = issue, $2 = the whole reason clause — ends this issue's pass
  # Leaves the issue exactly as it is: nothing is derived from a read that
  # did not answer, and nothing this pass staged is ever committed — `exit`
  # discards the subshell that holds the buffer. So a skip implies zero
  # `gh issue edit`, zero `gh issue comment`, and no log line claiming an
  # effect that never landed, wherever in the pass the failed read lives.
  # Called from the read itself, so no call site can forget to check — which
  # is why it exits rather than returns. The reason rides its own
  # `#$n:`-prefixed line (#247 D5), emitted directly: the skip is a fact
  # about the pass, not one of the effects the pass staged.
  emit "#$1: skipped this pass — $2"
  exit "$ISSUEFLOW_SKIP"
}

load_issueflow_config() { # $1 = labels.conf
  local conf="$1" line seen=false
  [ -f "$conf" ] || { echo "issueflow: missing config: $conf" >&2; return 1; }
  TRIAGE_ACTORS=()
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      triage-actors=*)
        [ "$seen" = false ] || {
          echo "issueflow: duplicate triage-actors line in $conf" >&2
          return 1
        }
        seen=true
        read -r -a TRIAGE_ACTORS <<<"${line#triage-actors=}"
        [ "${#TRIAGE_ACTORS[@]}" -gt 0 ] || {
          echo "issueflow: triage-actors must name at least one actor in $conf" >&2
          return 1
        }
        ;;
    esac
  done <"$conf"
  [ "$seen" = true ] || {
    echo "issueflow: missing triage-actors= line in $conf" >&2
    return 1
  }
}

is_triage_actor() {
  local actor
  for actor in "${TRIAGE_ACTORS[@]}"; do
    [ "$actor" = "$1" ] && return 0
  done
  return 1
}

has_issue_label() { grep -qxF "$1" <<<"$ISSUE_LABELS"; }

queue_decision() { # labels on stdin -> KEEP | ADD_NEEDS_TRIAGE | FLAG_CONFLICT
  local labels count=0 label categories=0
  labels="$(cat)"
  grep -qxF needs-triage <<<"$labels" && categories=$((categories + 1))
  grep -qxF epic <<<"$labels" && categories=$((categories + 1))
  for label in "${QUEUE_LABELS[@]}"; do
    if grep -qxF "$label" <<<"$labels"; then count=$((count + 1)); fi
  done
  [ "$count" -gt 0 ] && categories=$((categories + 1))
  if [ "$categories" -eq 0 ]; then echo ADD_NEEDS_TRIAGE
  elif [ "$categories" -gt 1 ] || [ "$count" -gt 1 ]; then echo FLAG_CONFLICT
  else echo KEEP
  fi
}

owner_class_decision() { # labels on stdin -> ADD_BUILDER | REMOVE_BUILDER | KEEP
  local labels label queue=false
  labels="$(cat)"
  for label in "${QUEUE_LABELS[@]}"; do
    grep -qxF "$label" <<<"$labels" && queue=true
  done
  if [ "$queue" = false ] || grep -qxF epic <<<"$labels" \
      || grep -qxF needs-triage <<<"$labels"; then
    echo KEEP
  elif grep -qxF operator <<<"$labels"; then
    if grep -qxF builder <<<"$labels"; then echo REMOVE_BUILDER; else echo KEEP; fi
  elif grep -qxF builder <<<"$labels"; then
    echo KEEP
  else
    echo ADD_BUILDER
  fi
}

author_decision() { # $1 = true when author is triage; labels on stdin
  local triage="$1" labels
  labels="$(cat)"
  if [ "$triage" = false ] && ! grep -qxF needs-triage <<<"$labels"; then
    echo ADD_NEEDS_TRIAGE
  else echo KEEP
  fi
}

claim_decision() { # $1 assignee count, $2 linked open PR, $3 age seconds
  local assignees="$1" open_pr="$2" age="$3"
  # Staleness wins over missing ownership: a stale unassigned claim is
  # derivably reclaimable, while a recent unassigned claim needs triage.
  if [ "$open_pr" = false ] && [ "$age" -gt "$STALE_AFTER" ]; then echo RECLAIM
  elif [ "$assignees" -eq 0 ]; then echo FLAG_UNASSIGNED
  else echo KEEP
  fi
}

claim_clock_exempt() { # labels on stdin -> EXEMPT | SWEEP
  local labels
  labels="$(cat)"
  # Cross-repo work has no local closing PR by construction (#68), so its
  # deliberate silence must share the one claim-clock gate with rulings. A
  # claim the operator set aside is quiet by order, the same way, and its
  # weekly reminder is the clock that watches it instead (#662).
  if grep -qxF offsite <<<"$labels" \
    || grep -qxF set-aside <<<"$labels" \
    || [ "$(ruling_stale_exempt <<<"$labels")" = EXEMPT ]; then
    echo EXEMPT
  else
    echo SWEEP
  fi
}

# A set-aside claim's own clock (#662): 7 days, the operator nudge's window.
SET_ASIDE_REMIND_AFTER=$((7 * 24 * 3600))

set_aside_decision() { # $1 queue state, $2 assignee count → REMIND | LEFTOVER
  # The flag means "this claim is reserved to its assignee". Anywhere else it
  # is a leftover the engine forgot to clear, and the machine only says so.
  if [ "$1" = claimed ] && [ "$2" -gt 0 ]; then echo REMIND; else echo LEFTOVER; fi
}

set_aside_reminder_decision() { # $1 now, $2 labeled epoch, $3 newest reminder epoch ("" = none)
  # → NUDGE | KEEP. The window runs from the later of the current `labeled`
  # event and the last reminder, so a fresh set-aside is never nudged at
  # once and a reminder from an earlier episode buys the new one nothing.
  local since="$2"
  if [ -n "$3" ] && [ "$3" -gt "$since" ]; then since="$3"; fi
  if [ "$(($1 - since))" -ge "$SET_ASIDE_REMIND_AFTER" ]; then echo NUDGE; else echo KEEP; fi
}

claim_decision_at() { # $1 assignee count, $2 linked open PR, $3 last activity epoch
  claim_decision "$1" "$2" "$((NOW - $3))"
}

claim_reclaim_marker() { # $1 = last activity epoch
  printf 'claim-reclaimed-%s\n' "$1"
}

refs_references() { # PR body on stdin -> local issue numbers named by Refs
  awk '
    {
      line = $0
      lower = tolower(line)
      if (match(lower, /(^|[^[:alnum:]_-])refs[[:space:]:]+/)) {
        line = substr(line, RSTART + RLENGTH)
        if (line ~ /^(#|([[:alnum:]_.-]+\/)?[[:alnum:]_.-]+#)[0-9]+/) {
          sub(/[.(;].*/, "", line)
          print line
        }
      }
    }
  ' | issue_references \
    | awk -F '\t' '$1 == "LOCAL" { print $2 }' | sort -nu
}

open_pr_issues_record() { # $1 rollup JSON, $2 issue numbers -> issue<TAB>state rows
  # One classification per PR, not per issue: a PR with four Refs has one
  # head, and grading it four times would be four jq invocations reaching the
  # same verdict. Called with no issues it emits nothing, so a PR linked to
  # nothing costs a `[ -n ]` and no process at all.
  local rollup="$1" numbers="$2" state n
  [ -n "$numbers" ] || return 0
  state="$(checks_state <<<"$rollup")"
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    printf '%s\t%s\n' "$n" "$state"
  done < <(sort -nu <<<"$numbers")
}

open_pr_issues() { # records on stdin: ROLLUP|CLOSING|BODY<TAB>value -> issue<TAB>state
  # The records arrive PR by PR and a ROLLUP record OPENS each PR's group, so
  # the accumulator flushes on the next ROLLUP and once at end of input. That
  # ordering is the query's (#440 D2), and it is why this stays a stream: the
  # alternative is holding every open PR's rollup in memory to join afterwards.
  #
  # A group that arrives with NO rollup record classifies UNREADABLE — the
  # honest answer, and the one D4 keeps silent. That is not a defensive
  # default: a caller that stopped selecting the sub-query would otherwise
  # have its PRs graded on a `{}` this function invented, and #101 D1's rule
  # is that the sweep never recomputes on facts it did not read.
  local kind value rollup='{}' numbers='' refs
  {
    while IFS=$'\t' read -r kind value; do
      case "$kind" in
        ROLLUP)
          open_pr_issues_record "$rollup" "$numbers"
          # Assigned by branch and not by `${value:-...}`: a brace default
          # there needs escaping, and the escaped form expands to a literal
          # backslash — which reaches jq as a parse error and leaves the head
          # state EMPTY, a sixth value no caller of this classifier knows.
          if [ -n "$value" ]; then rollup="$value"; else rollup='{}'; fi
          numbers='' ;;
        CLOSING)
          [ -n "$value" ] && numbers="$numbers$value"$'\n' ;;
        BODY)
          refs="$(refs_references <<<"$value")"
          [ -n "$refs" ] && numbers="$numbers$refs"$'\n' ;;
      esac
    done
    open_pr_issues_record "$rollup" "$numbers"
    # Deduped on the PAIR and never on the number alone: `-u` compares only
    # the key fields, so `-k1,1n` by itself would make two open PRs on one
    # issue duplicates whatever their heads say, and the survivor would be
    # whichever GitHub happened to page first. An issue cited by a chatty
    # green PR is exactly the issue whose own red PR would go missing, and a
    # stalled chain head is exactly the issue other PRs cite. Both readers
    # below already take several rows per issue.
  } | sort -t $'\t' -k1,1n -k2,2 -u
}

issue_has_open_pr() { # $1 issue; open-PR records on stdin
  # Field 1, never the whole line: the records carry the head state beside the
  # number now, and a line match would silently stop finding anything.
  awk -F '\t' -v n="$1" '$1 == n { found = 1 } END { exit !found }'
}

issues_with_failing_head() { # open-PR records on stdin -> issue numbers, deduped
  # FAILURE alone (#440 D4). PENDING, NONE and UNREADABLE are each a different
  # sentence from "this head is red", and UNREADABLE most of all: a failed
  # read is not a failed check. An issue with two open PRs, one red, counts —
  # its head cannot move until that PR does.
  awk -F '\t' '$2 == "FAILURE" { print $1 }' | sort -nu
}

issue_references() { # text on stdin -> LOCAL/CROSS<TAB>reference
  # A qualified reference belongs to another repository. Classify the whole
  # token before extracting numbers so rig#112 can never become local #112.
  { grep -Eo '([[:alnum:]_.-]+/)?[[:alnum:]_.-]+#[0-9]+|#[0-9]+' || true; } \
    | awk '
      index($0, "#") == 1 { print "LOCAL\t" substr($0, 2); next }
      { print "CROSS\t" $0 }
    '
}

blocked_reference_records() { # body on stdin -> classified reference records
  # Every occurrence of the marker contributes a clause. Binding to the first
  # occurrence alone dropped the later sentences of a repeated declaration
  # ("Blocked by #152. Blocked by #153. Blocked by #148 — …") and let earlier
  # prose that merely mentioned being blocked hijack the parse — the false
  # `ready` promotion on rig#154 (#184). Each clause runs to its own first
  # sentence terminator; declarations sometimes soft-wrap after a comma, so
  # an open clause continues across lines, and if prose omits the terminator
  # it retains to end of input. Unioning can over-retain — prose like "this
  # was blocked by #9 before the split" now contributes #9 — and that is the
  # correct direction of error: a stale `blocked` is a triage comment away,
  # a false `ready` sends a builder into work that cannot merge (#184).
  awk '
    BEGIN { marker = "blocked by" }
    {
      line = $0
      while (1) {
        if (!active) {
          start = index(tolower(line), marker)
          if (!start) next
          line = substr(line, start + length(marker))
          active = 1
        }
        if (match(line, /[.;]/)) {
          print substr(line, 1, RSTART - 1)
          line = substr(line, RSTART + 1)
          active = 0
        } else {
          print line
          next
        }
      }
    }
  ' | issue_references
}

blocked_references() { # body on stdin -> local issue numbers, one per line
  blocked_reference_records | awk -F '\t' '$1 == "LOCAL" { print $2 }' | sort -nu
}

blocked_cross_references() { # body on stdin -> qualified refs, one per line
  blocked_reference_records | awk -F '\t' '$1 == "CROSS" { print $2 }' | sort -u
}

blocked_parse_set() { # $1 local refs, $2 cross refs -> "{#7, #12}" | "{}"
  # The parse, rendered once. The comment, the marker and the log line all
  # read this one string, so the three can never disagree about what the
  # machine read. Both classes are shown because both are parsed: the locals
  # in the numeric order blocked_references answers, then the qualified
  # references blocked_cross_references answers — a cross-repo clause is as
  # capable of being readable-but-wrong as a local one.
  local rendered
  rendered="$(
    { [ -z "$1" ] || awk '{ print "#" $0 }' <<<"$1"
      [ -z "${2:-}" ] || printf '%s\n' "$2"
    } | awk '{ printf "%s%s", (NR > 1 ? ", " : ""), $0 } END { printf "\n" }'
  )"
  printf '{%s}\n' "$rendered"
}

blocked_parse_marker() { # $1 rendered set -> the echo's idempotency marker
  # Scoped to the SET's value, not to the issue and not to the sweep: the
  # marker names WHAT was echoed, and blocked_parse_echo_needed decides whether
  # it is still what the thread is saying.
  #
  # The identity is the DIGEST, not the slug beside it. Slugging is many-to-one
  # — `{acme/widgets#9}` and `{acme-widgets#9}` are both parses this reconciler
  # accepts, and both slug to `acme-widgets-9` — so a slug-keyed marker lets a
  # changed set find the old marker and say nothing, silence in precisely the
  # case the echo exists to speak about. Distinguishing `/` would close that
  # pair and leave the class: `-`, `_` and `.` are legal in a qualifier token
  # and all collapse the same way. The slug stays in front so a human reading
  # the raw comment can still see which set it belongs to; it decides nothing.
  state_marker blockers-parsed "$1"
}

state_marker() { # $1 = marker family, $2 = the state's rendered value
  # The one spelling of a value-keyed marker. Three flags now key on a state
  # that changes rather than on "have I ever said this" — the blocked-parse
  # echo (#252) and the two board flags (#293) — and a second implementation
  # of the slug-plus-digest rule is the drift a shared helper prevents.
  local slug digest
  slug="$(printf '%s' "$2" | tr -c '[:alnum:]' '-' | sed 's/--*/-/g; s/^-//; s/-$//')"
  digest="$(printf '%s' "$2" | sha256sum | cut -c1-12)"
  printf '%s-%s-%s\n' "$1" "${slug:-none}" "$digest"
}

blocked_parse_echo_needed() { # $1 issue, $2 this parse's marker → 0 echo, 1 quiet
  # Idempotency for the parse echo is against the LAST parse echo on the
  # thread, not against any historical one. ensure_comment's any-occurrence
  # grep is right for a flag like `blocked-unparseable`, whose question is
  # "have I ever said this"; it is wrong for a value that changes, whose
  # question is "is this still what I am saying". The difference is A -> B -> A:
  # under an any-occurrence search the return to A finds A's own first echo and
  # stays silent, leaving the thread's most recent echo asserting B while the
  # sweep gates on A. A stale parse presented as the current one is the exact
  # failure #252 exists to kill, and the third edit changed the parsed set, so
  # the criterion says it speaks.
  #
  # Comparing markers rather than re-rendering the last set keeps the digest as
  # the only identity: two sets are the same here iff blocked_parse_marker says
  # so, the same rule the marker itself is built on.
  state_echo_needed "$1" blockers-parsed "$2"
}

state_echo_needed() { # $1 issue, $2 family, $3 this state's marker → 0 echo, 1 quiet
  # The value-keyed dedup itself, family-scoped so each flag compares against
  # its OWN last word and never against another flag's (#293 D4 asks for the
  # declaration echo's mechanism exactly, and three families now share it).
  local bodies last
  guarded_read bodies gh api --paginate "repos/$REPO/issues/$1/comments" --jq '.[].body' \
    || skip_issue "$1" "could not read its comments: $(read_failure_reason "$READ_FAILURE_STDERR")"
  # The read fails closed above (#247 D1): an unreadable history skips the
  # issue rather than answering "nothing echoed yet" and re-posting.
  last="$(grep -o "<!-- issueflow:$2-[[:alnum:]-]* -->" <<<"$bodies" | tail -n 1)"
  [ "$last" != "<!-- issueflow:$3 -->" ]
}

blocked_decision() { # $1 local refs, $2 OPEN/CLOSED states, $3 cross-repo refs
  local refs="$1" states="$2" cross_refs="${3:-}"
  if [ -n "$cross_refs" ]; then echo FLAG_CROSS_REPO
  elif [ -z "$refs" ]; then echo FLAG_UNPARSEABLE
  elif grep -qxF OPEN <<<"$states"; then echo KEEP
  elif grep -qxF UNKNOWN <<<"$states"; then echo SKIP_UNREADABLE_DEPENDENCY
  else echo READY
  fi
}

epic_references() { # markdown task-list issue references from body on stdin
  # The progress view, read by HEADING like `membership_references` reads
  # `## Members`. The two parses stay separate rather than sharing a helper
  # (#349 D5): this one requires a checkbox — `## Task list` is a *task* list,
  # so an unchecked bullet under it is prose — and prints the WHOLE row, taking
  # every local reference in it, which is right for a progress view and wrong
  # for the membership record (#343 D2). A helper would have to parameterize
  # both differences, and the contrast is the thing worth writing down.
  #
  # What the two DO share is three rules — the marker class, the indentation
  # bound and the fence — stated identically here and there, and pinned to each
  # other by one test rather than to two transcribed literals (#349 D4, D6).
  #
  # A row is any Markdown list row, so the marker class is the whole CommonMark
  # set and exactly it — `-`, `*`, `+`, and 1 to 9 digits then `.` or `)`
  # (CommonMark 5.2). Recognising only `-` and `*` dropped three rows of five,
  # and the failure was silent at both ends: GitHub renders all five rows
  # identically, so nothing in the rendered issue tells a human their row is
  # invisible, and an empty reference set is indistinguishable from an
  # incomplete epic — `epic_decision "" ""` is `KEEP` — so an epic enumerated
  # under `+` sits complete and unannounced forever (#349).
  #
  # Indentation is bounded the same way and for the same reason: at most three
  # spaces open a row (CommonMark 4.4), and a leading tab is four columns of it
  # wherever indentation decides block structure. Past that bound the line is
  # not a top-level row — GitHub renders `    - [ ] #900` after `## Task list`
  # as `<pre><code>` — and enrolling one is a phantom child that holds the epic
  # at `KEEP` forever, the mirror of the phantom member that keeps a window
  # standing (#348, #349 D4). The heading takes the same bound, in BOTH the
  # positions a heading is read: `   ## Task list` is an `h2` to GitHub, so it
  # opens, and `   ## Dependencies` closes — an indented terminator used to run
  # the parse on into the next section and enrol its rows, which is the unsafe
  # direction of the pair (#349 D8).
  #
  # The fence rule is shared with `membership_references` verbatim (#349 D2,
  # D3), because the parse must agree with what GitHub renders: a heading
  # inside a code fence used to open the section, and a later real heading
  # re-opened it, so the two sets unioned and an example record quoted in a
  # fence enrolled its rows as real ones. A delimiter is `^ {0,3}` then a
  # backtick or tilde run — four columns, tab included, is an indented code
  # block and not a fence. The first delimiter opens; the next one whose
  # leading character matches closes, so a tilde line does not close a backtick
  # fence. Info strings are ignored and run length is not tracked, so a longer
  # inner run closes an outer fence: a bounded, documented approximation. An
  # unclosed fence therefore consumes the rest of the body — which is exactly
  # what GitHub renders too, and under-reading a body shown as one open code
  # block is the correct direction of error.
  awk '
    /^ {0,3}(```|~~~)/ {
      delim = $0; sub(/^ {0,3}/, "", delim); char = substr(delim, 1, 1)
      if (!in_fence) { in_fence = 1; fence_char = char }
      else if (char == fence_char) { in_fence = 0 }
      next
    }
    in_fence { next }
    tolower($0) ~ /^ {0,3}##[[:space:]]+task list[[:space:]]*$/ { in_list = 1; next }
    in_list && /^ {0,3}#/ { exit }
    in_list && /^ {0,3}([-*+]|[0-9]{1,9}[.)])[[:space:]]+\[[ xX]\]/ { print }
  ' | issue_references \
    | awk -F '\t' '$1 == "LOCAL" { print $2 }' | sort -nu
}

epic_decision() { # $1 refs, $2 states
  local refs="$1" states="$2"
  if [ -n "$refs" ] && ! grep -Eq '^(OPEN|UNKNOWN)$' <<<"$states"; then echo NUDGE
  else echo KEEP
  fi
}

# ---- the two board flags (#293): collision (#288) and window (#292) --------
#
# Both are ADVISORY and comment-only (#293 D1). The sweep never guesses
# intent, so neither writes a label, changes a state, or invents one: it
# states the board fact and triage resolves it. Both are also the first
# checks here whose input is the WHOLE board rather than one issue, so the
# facts are gathered once in main() and every decision below is pure over
# those records — one record per open issue, `number<TAB>labels<TAB>title`.
#
# Why they exist as guards at all: #288 and #292 are triage prose, and both
# failed silently on the same morning (2026-08-04) — #284 minted `ready`
# into a claimed file's function, and six `ready` non-members raced an
# emptying gate. #262 measured the pattern: the same class of rule, once in
# a guard, produced zero misses.

DELIVERABLE_PATH_PREFIXES=(actions/ lib/ bin/ .github/)

deliverable_key() { # $1 = one title segment -> its normalized key, or nothing
  # Normalized, because the 2026-08-04 miss spelled one deliverable two ways
  # — `actions/issueflow-reconcile` against plain `issueflow-reconcile` — so
  # exact-prefix matching would have missed the pair it was written for
  # (#293 D2). One leading path segment comes off, then every extension:
  # `issueflow-reconcile.test.sh` and `issueflow-reconcile.sh` are the same
  # spelling habit one more time.
  local key="$1" prefix
  key="${key#"${key%%[![:space:]]*}"}"
  key="${key%"${key##*[![:space:]]}"}"
  for prefix in "${DELIVERABLE_PATH_PREFIXES[@]}"; do
    [ "${key#"$prefix"}" = "$key" ] || { key="${key#"$prefix"}"; break; }
  done
  while [[ "$key" =~ \.[[:alnum:]]+$ ]]; do key="${key%.*}"; done
  # Case folds because the key is a spelling, not an identifier, and folding
  # only ever widens the match — the same direction of error the blocked
  # parse takes, and the cheap one: a false pair costs a comment a human
  # dismisses, a missed pair costs two builders one deliverable.
  printf '%s\n' "$key" | tr '[:upper:]' '[:lower:]'
}

deliverable_keys() { # title on stdin -> its deliverable keys, one per line
  local title prefix segment key
  IFS= read -r title
  # The issue contract forces every title to name its deliverable before the
  # em dash, so the key exists on every well-formed title by construction
  # (#288 D5). A title without one names no deliverable, and inventing a key
  # out of prose is the guessing this sweep never does — the malformed title
  # is triage's own contract to enforce, not this flag's to infer around.
  prefix="${title%%—*}"
  [ "$prefix" != "$title" ] || return 0
  # A multi-file deliverable joins its files with `+` and collides on any
  # segment: `TRIAGE.md + RELEASES.md` carries both keys.
  local segments=()
  IFS='+' read -r -a segments <<<"$prefix"
  # An issue answers a SET of keys, never a multiset. Normalization is
  # many-to-one by design — `issueflow-reconcile.sh + issueflow-reconcile.test.sh`
  # is one deliverable spelled twice, which is exactly the `+` shape D2 wrote
  # the segment rule for — and a repeated key makes `collision_flags`' scan
  # find the issue adjacent to itself, chaining it to its own number: the
  # comment would ask #402 to declare `Blocked by #402`. It corrupts the chain
  # between two such issues too, since each contributes two rows to one key.
  # Deduping here rather than in the index keeps the set property with the
  # function whose contract it is.
  { for segment in "${segments[@]}"; do
      key="$(deliverable_key "$segment")"
      [ -z "$key" ] || printf '%s\n' "$key"
    done
  } | awk '!seen[$0]++'
}

unblocked_claimable() { # $1 = comma-joined labels -> 0 when the issue is unblocked
  # THE one definition of `unblocked`, because #293 gives both flags one word
  # and one gloss on it: D2 as corrected reads "`unblocked` means open and not
  # `blocked` — carrying `ready` or `claimed`, with or without an open PR",
  # and D3b's first line says D3 uses D2's corrected `unblocked` and names the
  # domain as the claimable set. Two spellings of one spec word is how the
  # flags came to disagree about `needs-triage`, so there is one predicate and
  # both flags call it.
  #
  # `blocked` is out: a chained issue is the GOAL state of #288's rule, and
  # flagging it would report the fix as the defect. Anything else without
  # `ready` or `claimed` is out because it is not claimable — `needs-triage`
  # and a label-less issue are not states a builder can pick up, and an
  # unlabeled one is getting `needs-triage` from this very pass. An `epic` is
  # out by #288 D6 and #292 D1 alike — builders never pick it — and it carries
  # no queue label to admit it here anyway.
  case ",$1," in *,blocked,*) return 1 ;; esac
  case ",$1," in *,ready,*|*,claimed,*) return 0 ;; esac
  return 1
}

collision_in_scope() { # $1 = comma-joined labels -> 0 in the collision set
  unblocked_claimable "$1"
}

window_in_scope() { # $1 = comma-joined labels -> 0 subject to the window rule
  # The same `unblocked`, not a second reading of it. Excluding only
  # `blocked`/`epic` here admitted `needs-triage` and a
  # label-less issue, which left the sweep adding `needs-triage` to an
  # unlabeled issue and then, in the same pass, telling it about a membership
  # call made at mint time. Neither is claimable; #292's invariant is stated
  # over the claimable set (D3b), and `epic` is exempt because builders never
  # claim it.
  unblocked_claimable "$1"
}

board_flags_in_scope() { # $1 = queue state concluded by this issue's pass
  # The board snapshot decides which issues might owe a flag, but this pass
  # speaks only about the queue state it leaves behind (#327 D2).
  unblocked_claimable "$1"
}

collision_key_index() { # board records on stdin -> "key<TAB>number" in scope
  local n labels title key
  while IFS=$'\t' read -r n labels title; do
    [ -n "$n" ] || continue
    collision_in_scope "$labels" || continue
    while IFS= read -r key; do
      [ -z "$key" ] || printf '%s\t%s\n' "$key" "$n"
    done < <(deliverable_keys <<<"$title")
  done
}

collision_flags() { # key index on stdin -> "number<TAB>key=carrier[,key=carrier]"
  # A CHAIN, not a fan (#288 D3): within one key, each issue names the newest
  # open carrier below it, so the declaration the flag asks for releases
  # exactly one successor per close. Three issues on one deliverable draw two
  # comments — #257 naming #253, #284 naming #257 — never three pairs, which
  # is the fan the rule exists to forbid.
  #
  # One line per issue, its keys folded into one state: an issue carrying two
  # colliding deliverables has ONE offending state and owes one comment (D4),
  # the same shape the blocked-parse echo takes with its set.
  sort -t $'\t' -k1,1 -k2,2n \
    | awk -F '\t' '
        $1 == key { print $2 "\t" $1 "=" carrier }
        { key = $1; carrier = $2 }
      ' \
    | sort -t $'\t' -k1,1n -k2,2 \
    | awk -F '\t' '
        $1 != n { if (n != "") print n "\t" state; n = $1; state = $2; next }
        { state = state "," $2 }
        END { if (n != "") print n "\t" state }
      '
}

window_flags() { # $1 window members, $2 window carriers; records on stdin -> numbers
  local n labels title members="$1" carriers="$2"
  [ -n "$carriers" ] || return 0
  while IFS=$'\t' read -r n labels title; do
    [ -n "$n" ] || continue
    window_in_scope "$labels" || continue
    grep -qxF "$n" <<<"$members" && continue
    # The carrier is the graph's SINK, so the flag excludes it explicitly;
    # membership parsing is a separate decision and cannot prove this guard.
    grep -qxF "$n" <<<"$carriers" && continue
    printf '%s\n' "$n"
  done
}

blocker_graph_records() { # $1 open numbers; board JSON on stdin -> blocker<TAB>dependent
  local open_numbers="$1" board_json n body blocker
  board_json="$(cat)"
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    body="$(jq -r --argjson n "$n" '.[]
      | select((has("pull_request") | not) and .number == $n)
      | .body // ""' <<<"$board_json")"
    while IFS= read -r blocker; do
      [ -n "$blocker" ] || continue
      if grep -qxF "$blocker" <<<"$open_numbers"; then
        printf '%s\t%s\n' "$blocker" "$n"
      fi
    done < <(blocked_references <<<"$body")
  done < <(jq -r '.[] | select(has("pull_request") | not)
    | select((.labels // []) | map(.name) | index("blocked"))
    | .number' <<<"$board_json")
  return 0
}

blocker_graph_releasing_issues() { # $1 open numbers; board JSON on stdin -> numbers
  # A blocked issue with local declarations but no open local predecessor is
  # about to take the existing blockers-cleared path. The graph snapshot is
  # therefore stale for `idle` even before that issue's own turn arrives;
  # suppress the board-wide fact for this pass rather than announce that
  # nothing is claimable while the same pass makes something claimable (#426).
  local open_numbers="$1" board_json n body refs
  board_json="$(cat)"
  while IFS= read -r n; do
    [ -n "$n" ] || continue
    body="$(jq -r --argjson n "$n" '.[]
      | select((has("pull_request") | not) and .number == $n)
      | .body // ""' <<<"$board_json")"
    refs="$(blocked_references <<<"$body")"
    [ -n "$refs" ] || continue
    blocked_cross_references <<<"$body" | grep -q . && continue
    grep -qxFf <(printf '%s\n' "$open_numbers") <<<"$refs" || printf '%s\n' "$n"
  done < <(jq -r '.[] | select(has("pull_request") | not)
    | select((.labels // []) | map(.name) | index("blocked"))
    | .number' <<<"$board_json")
}

board_shape_flags() { # $1 threshold, $2 edges, $3 releasing, $4 stall depth, $5 red heads
  # Emits carrier<TAB>family<TAB>state. The graph is blocker -> dependent, so
  # a zero-indegree node is the chain head whose movement can release the
  # shape. Reachability remembers every visited vertex for one query, and the
  # deep walk stops at the configured threshold. Both costs are therefore
  # polynomial even on a branching graph, while malformed cycles terminate
  # instead of hanging the hourly sweep (#426 D1-D2).
  #
  # $4 and $5 are the stalled-head tripwire's inputs (#440): its own depth,
  # kept separate from $1 because the two thresholds answer different
  # questions, and the newline-separated issue numbers whose open PR head
  # classifies FAILURE. The classification happened upstream, in the one
  # place that reads a rollup; this function is still pure over its arguments.
  local threshold="$1" edges="$2" releasing="$3"
  local stall_threshold="$4" red_heads="$5"
  awk -F '\t' -v threshold="$threshold" -v edges="$edges" -v releasing="$releasing" \
    -v stall_threshold="$stall_threshold" -v red_heads="$red_heads" '
    function has_label(labels, label) {
      return ("," labels "," ~ "," label ",")
    }
    function reaches(cur, target,    e,nxt) {
      if (reach_seen[cur]) return 0
      reach_seen[cur] = 1
      for (e = 1; e <= edge_count; e++) {
        if (edge_from[e] != cur) continue
        nxt = edge_to[e]
        if (nxt == target || reaches(nxt, target)) return 1
      }
      return 0
    }
    # The limit is a parameter rather than the global it reads from, because
    # #440 gave this walk a second caller with a different depth. `deep`
    # passes `threshold` at its own call site below and is unchanged by that;
    # a copied walker would have been the alternative, and a copy of a
    # recursive bound is how the two answers drift apart.
    function threshold_path(cur, depth, path, limit,    e,nxt) {
      if (depth >= limit) {
        found_path = path
        return 1
      }
      path_seen[cur] = 1
      for (e = 1; e <= edge_count; e++) {
        if (edge_from[e] != cur) continue
        nxt = edge_to[e]
        if (!path_seen[nxt] && threshold_path(nxt, depth + 1, path " > #" nxt, limit)) {
          delete path_seen[cur]
          return 1
        }
      }
      delete path_seen[cur]
      return 0
    }
    function reachable_shape(root,    changed,e,i,n,node_list,edge_list) {
      # The displayed witness stops at the threshold, but marker identity
      # covers the complete reachable subgraph. Extending or branching a deep
      # shape therefore speaks without enumerating its simple paths (#426 D1).
      delete deep_reachable
      deep_reachable[root] = 1
      do {
        changed = 0
        for (e = 1; e <= edge_count; e++) {
          if (!deep_reachable[edge_from[e]] || deep_reachable[edge_to[e]]) continue
          deep_reachable[edge_to[e]] = 1
          changed = 1
        }
      } while (changed)
      node_list = ""
      for (i = 1; i <= node_count; i++) {
        n = node_order[i]
        if (deep_reachable[n]) node_list = node_list (node_list ? "," : "") "#" n
      }
      edge_list = ""
      for (e = 1; e <= edge_count; e++)
        if (deep_reachable[edge_from[e]] && deep_reachable[edge_to[e]])
          edge_list = edge_list (edge_list ? "," : "") "#" edge_from[e] ">#" edge_to[e]
      return "nodes=" node_list ";edges=" edge_list
    }
    BEGIN {
      red_count = split(red_heads, red_lines, "\n")
      for (i = 1; i <= red_count; i++)
        if (red_lines[i] != "") red_head[red_lines[i]] = 1
      count = split(edges, lines, "\n")
      for (i = 1; i <= count; i++) {
        split(lines[i], fields, "\t")
        if (fields[1] == "" || fields[2] == "") continue
        edge_count++
        edge_from[edge_count] = fields[1]
        edge_to[edge_count] = fields[2]
        vertex[fields[1]] = vertex[fields[2]] = 1
        outdegree[fields[1]]++
        indegree[fields[2]]++
      }
    }
    {
      n = $1
      node_order[++node_count] = n
      labels[n] = $2
      vertex[n] = 1
      if (has_label($2, "blocked")) { blocked[n] = 1; blocked_count++ }
      if (has_label($2, "ready") || has_label($2, "claimed")) movable_count++
    }
    END {
      # Kahn-prune the acyclic region before asking any reachability question.
      # Most boards are DAGs, so they pay O(VE) here and skip cycle DFS
      # entirely. A cycle and anything fed only by it remains as a candidate;
      # reaches(n,n) below separates the actual component from such tails.
      for (i = 1; i <= node_count; i++) {
        n = node_order[i]
        work_indegree[n] = indegree[n]
      }
      do {
        pruned = 0
        for (i = 1; i <= node_count; i++) {
          n = node_order[i]
          if (removed[n] || work_indegree[n]) continue
          removed[n] = 1
          pruned = 1
          for (e = 1; e <= edge_count; e++)
            if (edge_from[e] == n) work_indegree[edge_to[e]]--
        }
      } while (pruned)
      for (i = 1; i <= node_count; i++) {
        n = node_order[i]
        if (removed[n]) continue
        delete reach_seen
        if (reaches(n, n)) cyclic[n] = 1
      }

      # Idle is a board fact, but lands on each chain head where action can
      # change it. With no head at all the fallback is every blocked cycle
      # member — upstream component or downstream one — and never a blocked
      # node outside a cycle, however long the tail it sits on. The guard is
      # the missing head, which a graph carrying acyclic tails satisfies just
      # as a graph of nothing but cycles does (#444).
      if (blocked_count > 0 && movable_count == 0 && releasing == "") {
        head_count = 0
        blocked_list = ""
        for (i = 1; i <= node_count; i++) {
          n = node_order[i]
          if (blocked[n]) blocked_list = blocked_list (blocked_list ? "," : "") "#" n
          if (!indegree[n] && (outdegree[n] || blocked[n])) {
            idle_target[n] = 1
            head_count++
          }
        }
        if (head_count == 0)
          for (i = 1; i <= node_count; i++)
            if (blocked[node_order[i]] && cyclic[node_order[i]]) idle_target[node_order[i]] = 1
        edge_list = ""
        for (i = 1; i <= edge_count; i++)
          edge_list = edge_list (edge_list ? "," : "") "#" edge_from[i] ">#" edge_to[i]
        idle_state = blocked_count ":" blocked_list ":" edge_list
        for (i = 1; i <= node_count; i++) {
          n = node_order[i]
          if (idle_target[n]) print n "\tidle\t" idle_state
        }
      }

      # Deep is a threshold tripwire, not a longest-path report. Stop at the
      # first deterministic threshold-long path: the constant bound prevents
      # a branching DAG from turning the hourly audit exponential.
      for (i = 1; i <= node_count; i++) {
        n = node_order[i]
        if (indegree[n]) continue
        found_path = ""
        delete path_seen
        if (threshold_path(n, 1, "#" n, threshold))
          print n "\tdeep\t≥" threshold ":" found_path "\t" reachable_shape(n)
      }

      # Mutual reachability is the strongly connected component definition.
      # Rendering that component as state means an unchanged cycle is silent
      # while adding or removing a member speaks on every remaining carrier.
      for (i = 1; i <= node_count; i++) {
        n = node_order[i]
        if (!cyclic[n]) continue
        component = ""
        for (j = 1; j <= node_count; j++) {
          m = node_order[j]
          if (!cyclic[m]) continue
          delete reach_seen
          forward = (m == n || reaches(n, m))
          delete reach_seen
          backward = (m == n || reaches(m, n))
          if (forward && backward) component = component (component ? "," : "") "#" m
        }
        print n "\tcycle\t" component
      }

      # The stalled head (#440 D1): a chain deep enough to be worth queueing,
      # whose head is claimed, and whose head cannot move because its own PR
      # is red. Each of the three terms is load-bearing and none implies
      # another — a deep chain behind a green head is ordinary work, and a red
      # head with nothing behind it costs one builder an afternoon. The
      # conjunction is what a human found by hand on incubator#204.
      #
      # Head means zero indegree, as `deep` means it: the one issue whose
      # movement changes the shape, and the only place D8 posts. A member of a
      # cycle has no such head, and the `cycle` family reports it.
      for (i = 1; i <= node_count; i++) {
        n = node_order[i]
        if (indegree[n]) continue
        if (!has_label(labels[n], "claimed")) continue
        if (!red_head[n]) continue
        found_path = ""
        delete path_seen
        if (threshold_path(n, 1, "#" n, stall_threshold))
          print n "\tstalled\t≥" stall_threshold ":" found_path "\t" reachable_shape(n)
      }
    }
  '
}

membership_references() { # release body on stdin -> its enumerated members
  # The membership record (#343 D2), read by HEADING and never by a marker
  # phrase. `blocked_reference_records` unions every occurrence of its marker
  # and runs each clause to its own sentence terminator — deliberate, and the
  # right error direction for a `blocked` issue, but the wrong one here: a
  # release body is mostly narration ABOUT its members, so a phrase parser
  # takes references out of the prose. That is the mechanism that put
  # heavy-duty/crew's `0.2.0` epic inside its own gate. The heading match is
  # anchored for the same reason: crew#346 carries a literal
  # `## The members, in claim order` heading, which a substring match reads as
  # the record and an anchored one does not.
  #
  # One member per row, and it is the row's FIRST token after the list marker
  # and an optional checkbox. `epic_references` prints the whole row and takes
  # every local reference in it, which is right for a progress view and wrong
  # here — measured on crew#346, whose member rows carry merged PR numbers,
  # another repository's issues, and one issue annotated in its own row as
  # explicitly NOT a member of the window. A first token that is not a bare
  # local `#<number>` contributes nothing: silence, not a guess. A qualified
  # reference is never a member either, because a window is one repository's
  # DAG decided against one board read.
  #
  # A row is any Markdown list row, so the marker class is the whole CommonMark
  # set and exactly it — `-`, `*`, `+`, and 1 to 9 digits then `.` or `)`
  # (CommonMark 5.2). Recognising only some of them would drop a row a human
  # wrote, and reads, as a member: silence is the correct answer to a row whose
  # first token is not a bare local reference, and the wrong one to a member
  # enumerated under a marker this parse did not know. Recognising MORE than
  # them is the same error mirrored: `1234567890. #412` is not a list row to
  # any renderer, so reading it as one takes a member out of narration, and one
  # phantom open member keeps a window standing and suppresses its non-member
  # flag. The bound is written twice, in the row match and in the strip, and
  # both are pinned. `epic_references` matches the same class and the same
  # bound: #343 D7 held it byte-unchanged here, and #349 closed that gap on
  # the epic side, so the two records are now described by the same three
  # rules — marker class, indentation bound, fence — in the same words. What
  # still differs is the checkbox and row-vs-first-token, which is why there
  # is no shared helper (#349 D5).
  #
  # Indentation is bounded the same way and for the same reason: at most three
  # spaces open a row (CommonMark 4.4), and a leading tab is four columns of it
  # wherever indentation decides block structure. Past that bound the line is
  # not a top-level row, and which non-row it is depends on context this parse
  # does not carry — GitHub renders `    - #412` after `## Members` as
  # `<pre><code>` and the same bytes under a `- #N` row as a nested `<li>`. The
  # record is FLAT, so both are silence: an indented code block is not a row at
  # all, a sub-bullet annotating a member row is not a second member, and
  # enrolling either is the tenth digit's phantom-member direction one axis
  # over. Below the bound the answer goes the other way for the same reason: one
  # to three spaces is byte-identical to a top-level row a human indented, so it
  # enrols, and the sub-row that shape can also be is the price (#348).
  #
  # The HEADING takes that same bound, in both the positions a heading is read
  # (#349 D8). `   ## Members` is an `h2` to GitHub, so it opens the record;
  # `   ## Gate` closes it. The two positions failed in opposite directions and
  # the terminator's was the unsafe one — an indented terminator did not close
  # the record, so the parse ran into the next section and enrolled its rows,
  # standing a window over a board of non-members.
  #
  # The fence rule is shared with `epic_references` verbatim (#349 D2, D3),
  # because the parse must agree with what GitHub renders: a `## Members`
  # heading inside a code fence used to open the record, and a later real
  # heading re-opened it, so the two sets unioned and an example record quoted
  # in a fence enrolled its rows as real members. The body most likely to quote
  # the record's own form in a fence is exactly the one triage writes, so a
  # warning sentence was the weakest remedy available (#349 D2). A delimiter is
  # `^ {0,3}` then a backtick or tilde run — four columns, tab included, is an
  # indented code block and not a fence. The first delimiter opens; the next
  # one whose leading character matches closes, so a tilde line does not close
  # a backtick fence. Info strings are ignored and run length is not tracked,
  # so a longer inner run closes an outer fence: a bounded, documented
  # approximation. An unclosed fence consumes the rest of the body, which is
  # what GitHub renders too — under-reading a body shown as one open code block
  # is the correct direction of error, the same direction the marker gap and
  # the indentation bound already fail in.
  awk '
    /^ {0,3}(```|~~~)/ {
      delim = $0; sub(/^ {0,3}/, "", delim); char = substr(delim, 1, 1)
      if (!in_fence) { in_fence = 1; fence_char = char }
      else if (char == fence_char) { in_fence = 0 }
      next
    }
    in_fence { next }
    tolower($0) ~ /^ {0,3}##[[:space:]]+members[[:space:]]*$/ { in_record = 1; next }
    in_record && /^ {0,3}#/ { exit }
    in_record && /^ {0,3}([-*+]|[0-9]{1,9}[.)])[[:space:]]+/ {
      row = $0
      sub(/^ {0,3}([-*+]|[0-9]{1,9}[.)])[[:space:]]+/, "", row)
      sub(/^\[[ xX]\][[:space:]]+/, "", row)
      split(row, token, "[[:space:]]+")
      if (token[1] ~ /^#[0-9]+$/) print substr(token[1], 2)
    }
  ' | sort -nu
}

release_window_records() { # $1 carrier, $2 open numbers; refs on stdin -> carrier<TAB>member
  # A carrier is never a member of its own window (#327 D1, which #343 D5
  # inherits rather than re-decides). Remove it before deciding whether any
  # open member makes the window stand, and before returning every non-self
  # reference that contributes to WINDOW_MEMBERS. One function, so the two
  # readings below can never drift apart on that guard.
  local carrier="$1" open_numbers="$2" members member
  members="$(awk -v carrier="$carrier" '$0 != carrier')"
  [ -n "$members" ] || return 0
  grep -qxF -f <(printf '%s\n' "$open_numbers") <<<"$members" || return 0
  while IFS= read -r member; do
    [ -n "$member" ] && printf '%s\t%s\n' "$carrier" "$member"
  done <<<"$members"
}

release_window_gate() { # $1 carrier, $2 open issue numbers; body on stdin -> carrier<TAB>member
  # #327 D1's reading of a release issue's `Blocked by` set, kept whole and
  # kept driven. The window stopped consuming it at #343 D3 — a release
  # epic's declaration answers its predecessor gate and nothing else — so
  # what this keeps standing is the self-exclusion guard's other half: the
  # gate side and the membership side share release_window_records, and this
  # is where a change to it that only the gate could see reds.
  blocked_references | release_window_records "$1" "$2"
}

release_window_members() { # $1 carrier, $2 open issue numbers; body on stdin -> carrier<TAB>member
  # What the carrier decision reads (#343 D3). No fallback to the gate when
  # the record is absent (#343 D4): a release issue enumerating no membership
  # is not a carrier, and the board draws no window flag. A fallback would
  # reinstate the misreading for precisely the bodies that have not been
  # migrated, which is where it does its damage.
  membership_references | release_window_records "$1" "$2"
}

window_state() { # $1 = window carriers -> the rendered state, "#249" | "#249, #250"
  awk 'NF { printf "%s#%s", (shown++ ? ", " : ""), $1 } END { printf "\n" }' <<<"$1"
}

flag_for_issue() { # $1 = issue, $2 = flag records "number<TAB>state"
  awk -F '\t' -v n="$1" '$1 == n { print $2 }' <<<"$2"
}

shape_flag_for_issue() { # $1 issue, $2 family, $3 records -> state
  awk -F '\t' -v n="$1" -v family="$2" \
    '$1 == n && $2 == family { print $3 }' <<<"$3"
}

shape_flag_identity_for_issue() { # $1 issue, $2 family, $3 records -> identity
  awk -F '\t' -v n="$1" -v family="$2" \
    '$1 == n && $2 == family { print $4 }' <<<"$3"
}

graph_marker_state() { # $1 rendered state, $2 optional full graph identity
  local state="$1" identity="${2:-}" digest
  if [ -z "$identity" ]; then
    printf '%s\n' "$state"
    return
  fi
  digest="$(printf '%s' "$identity" | sha256sum | cut -c1-12)"
  printf '%s:%s\n' "$state" "$digest"
}

offsite_cross_referenced_prs() { # timeline JSON on stdin -> owner/repo#N
  jq -r '
    .[]
    | select(.event == "cross-referenced")
    | .source.issue
    | select(.pull_request != null)
    | select(.repository.full_name != null and .number != null)
    | "\(.repository.full_name)#\(.number)"
  ' | sort -u
}

offsite_resolved_decision() { # PR states on stdin -> NUDGE | QUIET
  local states
  states="$(cat)"
  if [ -n "$states" ] && ! grep -Eq '^(OPEN|UNKNOWN)$' <<<"$states"; then
    echo NUDGE
  else
    echo QUIET
  fi
}

issue_payload_valid() { # $1 = the requested issue; payload on stdin
  # The second of D3's two required guards, and neither subsumes the other.
  # The status check catches the 504 whose body is GitHub's JSON error object
  # — valid JSON that passes every jq guard and empties the label set. THIS
  # one catches an HTTP 200 whose body is `null`, which exits 0 and empties it
  # just the same. `.number` is checked against the issue asked for, so a
  # payload about some other issue can never be reconciled as this one.
  jq -e --arg n "$1" '
    type == "object" and (.number | tostring) == $n and (.labels | type) == "array"
  ' >/dev/null 2>&1
}

skipped_tail() { # $1 = skip count, $2 = the issue numbers → the D6 line, or nothing
  # `reconciled.` stays byte-identical when the pass was whole — tests pin that
  # exact string, and #101 D1 is the precedent for not folding new text into a
  # matched line. A partial pass says so on a line of its own, after it, so a
  # consumer reading only the tail of a job log can see it.
  [ "$1" -gt 0 ] || return 0
  if [ "$1" -eq 1 ]; then
    printf '%s issue skipped this pass on an unreadable fact: %s\n' "$1" "$2"
  else
    printf '%s issues skipped this pass on unreadable facts: %s\n' "$1" "$2"
  fi
}

lost_writes_tail() { # $1 = lossy issue count, $2 = the issue numbers → the line, or nothing
  # The write side of the line above, in the same register and for the same
  # reason (#519 D2): a reader of a job log's tail can tell a clean pass from
  # a lossy one without reading stderr. `reconciled.` stays byte-identical on
  # a clean pass and this line does not exist there, so the steady state every
  # consumer reads hourly is unchanged.
  [ "$1" -gt 0 ] || return 0
  if [ "$1" -eq 1 ]; then
    printf '%s issue lost a board write this pass: %s\n' "$1" "$2"
  else
    printf '%s issues lost board writes this pass: %s\n' "$1" "$2"
  fi
}

# API edge. Marker comments make warnings and nudges idempotent across sweeps.
ensure_comment() { # $1 issue, $2 marker, $3 message
  local n="$1" marker="$2" message="$3"
  if issue_comment_has_marker "$n" "$marker"; then return; fi
  run gh issue comment "$n" -R "$REPO" --body "<!-- issueflow:$marker -->
$message" >/dev/null
}

issue_comment_has_marker() { # $1 issue, $2 marker → 0 found, 1 genuinely absent
  # A failed read used to answer "no marker", which re-posts the comment the
  # marker exists to suppress — absence of evidence read as evidence of
  # absence (#247 D1). It cannot be a return value: every caller treats
  # non-zero as "absent", so the skip is taken here, at the read.
  local bodies
  guarded_read bodies gh api --paginate "repos/$REPO/issues/$1/comments" --jq '.[].body' \
    || skip_issue "$1" "could not read its comments: $(read_failure_reason "$READ_FAILURE_STDERR")"
  grep -qF "<!-- issueflow:$2 -->" <<<"$bodies"
}

reference_states() { # $1 issue, $2 output variable; refs on stdin
  local issue="$1" states_var="$2" ref state collected=""
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    guarded_read state gh api "repos/$REPO/issues/$ref" --jq '.state' \
      || skip_issue "$issue" \
        "could not read dependency #$ref: $(read_failure_reason "$READ_FAILURE_STDERR")"
    case "$state" in
      open) collected="${collected:+$collected$'\n'}OPEN" ;;
      closed) collected="${collected:+$collected$'\n'}CLOSED" ;;
      *) skip_issue "$issue" \
        "dependency #$ref answered a state other than open or closed" ;;
    esac
  done
  printf -v "$states_var" '%s' "$collected"
}

offsite_pr_states() {
  local ref repo number state
  while IFS= read -r ref; do
    [ -n "$ref" ] || continue
    repo="${ref%#*}"
    number="${ref##*#}"
    state="$(gh api "repos/$repo/pulls/$number" --jq '.state' 2>/dev/null || echo UNKNOWN)"
    case "$state" in open) echo OPEN ;; closed) echo CLOSED ;; *) echo UNKNOWN ;; esac
  done
}

offsite_timeline() { # unreadable timelines are deliberately silent
  gh api --paginate "repos/$REPO/issues/$1/timeline" 2>/dev/null || return 1
}

issue_activity_at() { # $1 issue, $2 created_at, $3 with-assignment|comments-only
  # One body, two clocks over it — a second activity computation is the drift
  # the reuse exists to prevent, and the two callers below are the whole
  # difference between them.
  #
  # Both reads are checked, and a failure reports rather than answering an age
  # (#247 D1). Swallowed, the comments read falls back to `created_at`, and a
  # `claimed` issue created months ago but commented on seconds earlier is
  # reclaimed — the live builder unassigned, under a comment asserting 48
  # hours of silence. `needs-triage` is cheap to remove; that is not.
  # gh's stderr is left to flow to this function's own, where the caller's
  # guarded_read captures it for the reason line.
  local n="$1" created="$2" mode="$3" comments timeline="" latest
  comments="$(gh api --paginate "repos/$REPO/issues/$n/comments" --jq '.[].created_at')" \
    || return 1
  if [ "$mode" = with-assignment ]; then
    timeline="$(gh api --paginate "repos/$REPO/issues/$n/timeline" \
      --jq '.[] | select(.event == "assigned") | .created_at')" || return 1
  fi
  latest="$(printf '%s\n%s\n%s\n' "$created" "$comments" "$timeline" | sort | tail -n1)"
  date -d "$latest" +%s
}

last_issue_activity() { # $1 issue, $2 created_at → epoch; non-zero if a read failed
  # The claim clock, and only the claim clock (#284). Assignment is the claim
  # itself. Ignoring it would let an old issue be reclaimed in the seconds
  # between assignment and its required draft PR. The ruling clock no longer
  # rides here: an assignment says nothing about whether the decider
  # answered, and counting it let claiming a flagged issue buy its
  # escalation another 7 quiet days.
  issue_activity_at "$1" "$2" with-assignment
}

last_issue_comment_activity() { # $1 issue, $2 created_at → epoch; non-zero on a failed read
  # The operator nudge and issue-side ruling clocks (#284): on an issue, a
  # comment is the only substantive activity toward either obligation. Same
  # computation as the claim clock, one input fewer: under `needs-ruling` the
  # assignment is the *claim's* fact, and counting it silenced the escalation
  # at exactly the moment somebody started working through it.
  #
  # A comment the sweep itself wrote is still activity here, deliberately:
  # the nudge carries no marker, so its own comment is what rate-limits it,
  # and no machine comment can be exempted without exempting that one too.
  # Reading authorship back into the clock would mean a body read this issue
  # forbids.
  #
  # NO authorship filter belongs in this function or in issue_activity_at
  # (#534 D6). The ruling clock alone excludes a party, and it has its own
  # computation below: the evidence, operator and claim clocks ask whether
  # owed work arrived — a relation with no flag-setter in it — and narrowing
  # them here would stop the claim clock seeing a builder's own comments.
  issue_activity_at "$1" "$2" comments-only
}

last_issue_ruling_activity() { # $1 issue, $2 created_at → epoch; non-zero on a failed read
  # The ruling nudge's clock, and only it (#534 D1/D2). Deliberately NOT
  # issue_activity_at with a third mode: that computation serves three clocks
  # that must keep counting every comment (D6), and the difference here is not
  # which sources are read but which authors count — the setter's comments are
  # not activity on the wait they are silencing, and the clock floors at the
  # current `labeled` event rather than at the item's creation.
  #
  # The COMMENTS read is checked, and a failure reports rather than answering
  # an age, exactly as the clocks above do (#247 D1): swallowed, this one
  # would fall back to a value that nudges a decider answered yesterday.
  #
  # The TIMELINE read is deliberately soft, and that is #284 D1 held to on a
  # path that now reads the timeline again. A failed timeline read must not
  # skip the whole issue: it stopped being an input to any clock, and holding
  # an unrelated blockers->ready flip hostage to it is exactly what that
  # narrowing removed. Nothing is invented either — the only consumer of this
  # clock is reconcile_ruling's nudge, which re-reads the same timeline and
  # stands down when it cannot read it or sees no `labeled` event, so the
  # fallback below reaches no verdict unless that second read disagrees with
  # this one. The fallback itself is the unfiltered, unfloored max, and it is
  # NOT uniformly conservative: it holds a nudge back whenever a comment or
  # `created_at` is the newest fact, but when the flag is newer than both, the
  # floored clock is the HIGHER of the two and the fallback leans toward
  # nudging. What bounds it is the second read, not the direction. The residual
  # is the narrow case where this read fails and that one heals — which
  # resurrects the #534 D2 misreport (a 90-day item, an hour-old flag, "no
  # activity for 90 days") on that one pass, where shipped `main` does it on
  # every pass.
  local n="$1" created="$2" flags="" rc=0 setter labeled comments
  flags="$(ruling_flag_row "$n")" || rc=$?
  comments="$(gh api --paginate "repos/$REPO/issues/$n/comments" \
    --jq '.[] | [.user.login, .created_at] | @tsv')" || return 1
  if [ "$rc" != 0 ]; then
    date -d "$(printf '%s\n%s\n' "$created" "$(cut -f2 <<<"$comments")" \
      | sort | tail -n1)" +%s
    return 0
  fi
  setter="${flags%%$'\t'*}"
  labeled="${flags##*$'\t'}"
  date -d "$(ruling_clock_at "$setter" "$labeled" <<<"$comments")" +%s
}

reconcile_board_flags() { # $1 issue, $2 concluded queue state — board flags (#293)
  # Dedup is the declaration echo's, per family (#293 D4): the marker is
  # keyed to the offending state's VALUE and compared against this family's
  # last word on the thread, so a state that changes speaks and a state that
  # stands is silent. What that buys over ensure_comment's any-occurrence
  # grep is the A -> B -> A case — an issue that collides with #257, is
  # re-declared against #284, and collides with #257 again is saying
  # something new each time, and an any-occurrence marker would go quiet on
  # the third. What it does not buy is the state that resolves and returns
  # unchanged: nothing is posted at the resolution, so the thread's last word
  # is still the state itself and the return is silent. That is the echo's
  # own boundary, and it is the right one here — the flag speaks about a
  # board fact that is true right now, and a board where the fact never
  # changed has nothing new to say.
  local n="$1" state identity marker rendered count path family message snapshot_state label
  if board_flags_in_scope "$2"; then
    state="$(flag_for_issue "$n" "${COLLISION_FLAGS:-}")"
    if [ -n "$state" ]; then
      marker="$(state_marker collision "$state")"
      if state_echo_needed "$n" collision "$marker"; then
        rendered="$(tr ',' '\n' <<<"$state" \
          | awk -F= '{ print "- `" $1 "` — also carried by #" $2 }')"
        run gh issue comment "$n" -R "$REPO" --body "<!-- issueflow:$marker -->
This issue and the issue named beside each key below are both open and
unblocked, and their titles name the same deliverable:

$rendered

That owes a **collision edge**, and #288 makes it unconditional: a deliverable
already carried by an open \`ready\`, \`claimed\` or \`blocked\` issue owes
\`Blocked by #N\` on the newer issue, naming the newest open carrier, so each
close releases exactly one successor. Disjoint regions do not waive it —
\`ready\` must mean claimable concurrently with every other \`ready\` issue,
and an undeclared collision sends two builders at one deliverable.

The key is the title's em-dash prefix, normalized: one leading \`actions/\`,
\`lib/\`, \`bin/\` or \`.github/\` segment comes off, then every extension, and
a \`+\`-joined title matches on any segment. That is what the machine read,
never a judgment about what the deliverable is — if two spellings normalized
to one deliverable that is really two, say so and no edge is owed.

*Comment only: nothing on this path writes a label or changes a state. The
marker carries the collision itself, so an unchanged one never re-posts.*" >/dev/null
        log "#$n: collision flag — $state"
      fi
    fi

    state="$(flag_for_issue "$n" "${WINDOW_FLAGS:-}")"
    if [ -n "$state" ]; then
      marker="$(state_marker window-nonmember "$state")"
      if state_echo_needed "$n" window-nonmember "$marker"; then
        run gh issue comment "$n" -R "$REPO" --body "<!-- issueflow:$marker -->
A release window is standing ($state) and this issue is neither one of its
members nor an \`epic\`.

#292's invariant: during a standing window — an open \`release\`-labeled issue
with a non-empty membership record — the \`ready\` set is a subset of that
record, \`epic\` exempt. Every mint during a window is a
membership call, binary, made at mint time: **behind the gate**, this issue's
own Dependencies declare the release issue as a blocker and the sweep releases
it when the release closes; or **into the graph**, three writes in one tick —
this issue declares its immediate predecessors, every member whose immediate
predecessor it becomes re-points to it, and the release issue gains a row for
this issue in its membership record. Silence is not a state.

Membership is read from the release issue's own \`## Members\` record: the rows
under that heading, one member each, the row's first token a bare \`#N\` and
everything after it prose. A \`Blocked by\` declaration on a release issue
answers its predecessor gate and never its membership (#343).

*Comment only: nothing on this path writes a label or changes a state. The
marker carries the window itself, so an unchanged one never re-posts.*" >/dev/null
      # "unblocked", not "ready": the flag fires on `claimed` too, PR in
      # flight or not, which is the one wording #293 D3b went out of its way
      # to correct. The log line is read by a human deciding whether the
      # sweep understood the board, so it says what the predicate says.
        log "#$n: window flag — an unblocked non-member under $state"
      fi
    fi
  fi

  # Emit only when this issue still has the queue state from which the board
  # snapshot derived its flag. The same five-label set is concluded by
  # reconcile_issue; omitting epic or needs-triage would silence stable heads,
  # while an initially unlabeled issue correctly waits for the next pass.
  local snapshot_labels
  snapshot_labels="$(awk -F '\t' -v n="$n" '$1 == n {
    split($2, labels, ",")
    for (i in labels) print labels[i]
  }' <<<"${BOARD_RECORDS:-}")"
  snapshot_state=""
  for label in needs-triage epic "${QUEUE_LABELS[@]}"; do
    grep -qxF "$label" <<<"$snapshot_labels" && snapshot_state="$label"
  done
  [ "$snapshot_state" = "$2" ] || return 0
  for family in idle deep cycle stalled; do
    state="$(shape_flag_for_issue "$n" "$family" "${SHAPE_FLAGS:-}")"
    [ -n "$state" ] || continue
    identity="$(shape_flag_identity_for_issue "$n" "$family" "${SHAPE_FLAGS:-}")"
    marker="$(state_marker "graph-$family" "$(graph_marker_state "$state" "$identity")")"
    state_echo_needed "$n" "graph-$family" "$marker" || continue
    case "$family" in
      idle)
        count="${state%%:*}"
        message="The issue queue is **idle by construction**: it has zero open
\`ready\` issues and zero open \`claimed\` issues while $count open issues are
\`blocked\`. Nothing is claimable. An operator or triage must decide which
edge to invert, following #425's priority route." ;;
      deep)
        count="${state%%:*}"
        path="${state#*:}"
        message="This blocker chain is $count issues deep: $path.

The configured deep-chain threshold is **$GRAPH_DEEP_THRESHOLD**. At or above
that depth the chain serializes the fleet; consider whether a member belongs
at the front before preserving this order." ;;
      cycle)
        message="These open issues form a blocker cycle: ${state//,/, }.

Nothing in this set can ever release another member. The set is dead until
triage or an operator breaks the cycle by hand." ;;
      stalled)
        count="${state%%:*}"
        path="${state#*:}"
        message="This issue is \`claimed\`, its open PR head is failing, and it heads a
blocker chain $count issues deep: $path.

The configured stalled-chain threshold is **$GRAPH_STALLED_THRESHOLD**. At or
above that depth a red head stops being one builder's fix round and becomes
the whole chain's, because nothing behind it can be claimed until this head
moves. Service this head's red — through \`rerun-owed\` where no fleet
identity holds the right to rerun it (#423) — or re-order the chain per
#425; waiting is the one move that changes nothing.

The head is read with the same classifier that decides \`blocker:ci-red\`, so
this flag and that label never disagree. \`rerun-owed\` does not exempt a head
from it: that label says the builder owes nothing, not that the board does." ;;
    esac
    run gh issue comment "$n" -R "$REPO" --body "<!-- issueflow:$marker -->
$message

*Comment only: this tripwire writes no label, changes no queue state, and
re-points no edge. Its per-family marker carries the current graph shape, so
an unchanged shape never re-posts and a changed one speaks.*" >/dev/null
    log "#$n: $family graph flag — $state"
  done
}

reconcile_issue() {
  local n="$1" decision refs cross_refs states age operator_age ruling_age created assignees open_pr=false label owners
  local parsed_set="" parse_marker=""
  local attention_active=true attention_suppression=""
  local concluded_queue_state=""
  for label in needs-triage epic "${QUEUE_LABELS[@]}"; do
    has_issue_label "$label" && concluded_queue_state="$label"
  done
  decision="$(queue_decision <<<"$ISSUE_LABELS")"
  case "$decision" in
    ADD_NEEDS_TRIAGE)
      concluded_queue_state=needs-triage
      run gh issue edit "$n" -R "$REPO" --add-label needs-triage >/dev/null
      log "#$n: needs-triage (no queue state)" ;;
    FLAG_CONFLICT)
      ensure_comment "$n" queue-conflict \
        'The issue-flow sweep found conflicting queue labels. It cannot infer intent safely; triage must leave exactly one of `needs-triage`, `epic`, `ready`, `claimed`, or `blocked`.'
      log "#$n: conflicting queue labels; flagged"
      return ;;
  esac

  # `builder` is the sweep's rendering of the hand-set `operator` decision.
  # The taxonomy row arrives only after a consumer's bootstrap press, so the
  # whole derivation is skipped before that press and the rest of the issue
  # pass continues (#562 D2/D9).
  if [ "$BUILDER_LABEL_AVAILABLE" = true ]; then
    case "$(owner_class_decision <<<"$ISSUE_LABELS")" in
      ADD_BUILDER)
        run gh issue edit "$n" -R "$REPO" --add-label builder >/dev/null
        log "#$n: derived builder owner class" ;;
      REMOVE_BUILDER)
        run gh issue edit "$n" -R "$REPO" --remove-label builder >/dev/null
        log "#$n: removed derived builder owner class (operator owns it)" ;;
    esac
  fi

  # Read the operator clock before any queue branch can write a comment. The
  # nudge is cross-cutting, so a blocked parse echo or a claim diagnostic must
  # not buy the operator another quiet week merely by running earlier in this
  # pass. Comments alone count; label churn and assignments are board facts,
  # not progress on the operator-owned work (#491).
  if has_issue_label operator; then
    created="$(jq -r '.created_at' <<<"$ISSUE_JSON")"
    guarded_read operator_age last_issue_comment_activity "$n" "$created" \
      || skip_issue "$n" "could not read its activity history: $(read_failure_reason "$READ_FAILURE_STDERR")"
  fi

  # The ruling clock, read here for the same reason and one more. Here means
  # before EVERY branch below and before the two cross-cutting nudges, so no
  # comment this pass writes can date the item it is about to nudge (#284,
  # #534 D4) — the branches that used to hand this block a value are exactly
  # the branches that post first, and that is why the read moved up rather
  # than being reused down there.
  #
  # It no longer rides the operator or evidence read, which are the same
  # computation as each other and a different one from this: under #534 D1
  # the ruling clock drops the flag-setter's comments and floors at the
  # current `labeled` event, so a shared value would answer a different
  # question with the same number. Two reads on an item carrying both flags,
  # and only on items carrying this one.
  if has_issue_label needs-ruling; then
    created="$(jq -r '.created_at' <<<"$ISSUE_JSON")"
    guarded_read ruling_age last_issue_ruling_activity "$n" "$created" \
      || skip_issue "$n" "could not read its activity history: $(read_failure_reason "$READ_FAILURE_STDERR")"
  fi

  if has_issue_label claimed; then
    assignees="$(jq '.assignees | length' <<<"$ISSUE_JSON")"
    issue_has_open_pr "$n" <<<"${OPEN_PR_ISSUES:-}" && open_pr=true
    # The ruling clock is already in hand, read above this branch and before
    # the reclaim notice or claimed-unassigned flag can post (#284). Two
    # clocks on purpose:
    # `age` below counts the assignment because the assignment IS the claim;
    # the ruling waits on a human, and an assignment says nothing about
    # whether the decider answered.
    created="$(jq -r '.created_at' <<<"$ISSUE_JSON")"
    guarded_read age last_issue_activity "$n" "$created" \
      || skip_issue "$n" "could not read its activity history: $(read_failure_reason "$READ_FAILURE_STDERR")"
    if [ "$(claim_clock_exempt <<<"$ISSUE_LABELS")" = EXEMPT ]; then
      # Legitimately quiet work does not run the reclaim clock. Only the
      # clock stops: an unassigned claim is still a repair the decision must
      # see, so it runs on a zero age rather than being skipped.
      decision="$(claim_decision "$assignees" "$open_pr" 0)"
    else
      decision="$(claim_decision_at "$assignees" "$open_pr" "$age")"
    fi
    case "$decision" in
      FLAG_UNASSIGNED)
        ensure_comment "$n" claimed-unassigned \
          'This issue is `claimed` but has no assignee. The sweep cannot infer an owner; triage must repair the claim.' ;;
      RECLAIM)
        # The last-activity epoch identifies a claim episode. A fixed marker
        # hid the required comment when the same issue was later claimed and
        # reclaimed again.
        ensure_comment "$n" "$(claim_reclaim_marker "$age")" \
          'This claim has no linked open PR and no activity for 48 hours. The sweep is reclaiming it for the ready queue.'
        owners="$(jq -r '[.assignees[].login] | join(",")' <<<"$ISSUE_JSON")"
        if [ -n "$owners" ]; then
          run gh issue edit "$n" -R "$REPO" --remove-assignee "$owners" \
            --remove-label claimed --add-label ready >/dev/null
        else
          run gh issue edit "$n" -R "$REPO" --remove-label claimed --add-label ready >/dev/null
        fi
        concluded_queue_state=ready
        log "#$n: stale claim reclaimed -> ready" ;;
    esac
    [ "$decision" != FLAG_UNASSIGNED ] || attention_suppression=claimed-unassigned
    if has_issue_label offsite; then
      local timeline
      if timeline="$(offsite_timeline "$n")"; then
        refs="$(offsite_cross_referenced_prs <<<"$timeline")"
        states="$(offsite_pr_states <<<"$refs")"
        if [ "$(offsite_resolved_decision <<<"$states")" = NUDGE ]; then
          ensure_comment "$n" offsite-resolved \
            "$(tr '\n' ' ' <<<"$refs" | sed 's/[[:space:]]*$//') is closed; this issue's \`offsite\` flag is still up. Clear it and close the issue, or say what is still outstanding. @$(jq -r '.assignees[0].login' <<<"$ISSUE_JSON")"
          log "#$n: resolved offsite PRs nudged"
        fi
      fi
    fi
  elif has_issue_label blocked; then
    refs="$(blocked_references <<<"$(jq -r '.body // ""' <<<"$ISSUE_JSON")")"
    cross_refs="$(blocked_cross_references <<<"$(jq -r '.body // ""' <<<"$ISSUE_JSON")")"
    # The parse is echoed before any verdict is derived from it (#252). The
    # clause parse is exact and unforgiving, and its output was invisible:
    # crew#308 silently parsed a negated "no longer blocked by #221" as a
    # blocker, crew#71 spent five days as an unresolvable queue conflict, and
    # crew#284's declaration had to be re-derived by hand-running the parser.
    # Every one of those was found by a human running the parser, hours or
    # days late. `blocked-unparseable` already catches the UNREADABLE
    # declaration; this catches the readable-but-wrong one, which no flag can
    # detect because the machine cannot judge what a human meant — only state
    # what it read, and let the human see the divergence in one sweep.
    #
    # The illustrative `#9` in the body below is code-spanned for the same
    # reason `blocked-unparseable` code-spans its `Blocked by #N`: an
    # unbackticked `#N` in a comment this sweep posts on a cron linkifies, and
    # writes a "mentioned in" event onto an unrelated issue once per echo.
    parsed_set="$(blocked_parse_set "$refs" "$cross_refs")"
    parse_marker="$(blocked_parse_marker "$parsed_set")"
    if blocked_parse_echo_needed "$n" "$parse_marker"; then
      run gh issue comment "$n" -R "$REPO" --body "<!-- issueflow:$parse_marker -->
This issue's \`Blocked by\` declarations parse to: $parsed_set

That is the exact set this sweep gates on — what the machine read, never a
judgment about whether it is what you meant. The parse unions every clause it
finds, so a sentence like \`no longer blocked by #9\` contributes \`#9\` like
any other; over-retaining is the deliberate direction of error, because a stale
\`blocked\` is a triage comment away and a false \`ready\` sends a builder into
work that cannot merge. If this set names something you did not declare, or
omits something you did, edit the declaration — the next sweep echoes the
correction.

*Comment only: nothing on this path writes a label. The marker carries the set
itself, so a parse unchanged since the last echo never re-posts.*" >/dev/null
    fi
    log "#$n: blocked declarations parse to $parsed_set"
    reference_states "$n" states <<<"$refs"
    decision="$(blocked_decision "$refs" "$states" "$cross_refs")"
    case "$decision" in
      FLAG_CROSS_REPO)
        ensure_comment "$n" blocked-cross-repo \
          "This issue's \`Blocked by\` declaration names cross-repo dependencies that the sweep cannot resolve: $(tr '\n' ' ' <<<"$cross_refs" | sed 's/[[:space:]]*$//'). Triage must verify those dependencies and flip this issue to \`ready\` by hand." ;;
      FLAG_UNPARSEABLE)
        ensure_comment "$n" blocked-unparseable \
          'This issue is `blocked`, but its body has no parseable `Blocked by #N` declaration. The sweep will not guess the dependency.' ;;
      SKIP_UNREADABLE_DEPENDENCY)
        skip_issue "$n" "a dependency state was unreadable" ;;
      READY)
        ensure_comment "$n" blockers-cleared \
          'Every issue named by `Blocked by` is closed. The sweep is moving this issue to `ready`.'
        run gh issue edit "$n" -R "$REPO" --remove-label blocked --add-label ready >/dev/null
        concluded_queue_state=ready
        log "#$n: blockers closed -> ready" ;;
    esac
  elif has_issue_label epic && [ "$PLANNING" = crew ]; then
    # planning=crew (#652): the plan lives in crew, so ceremony's epic sweep
    # and its two nudges — release-init-due and epic-complete — stand down.
    # The epic keeps its queue label and every other duty below; the parser
    # itself is untouched (frozen: bug fixes only).
    log "#$n: epic sweep off (planning=crew)"
  elif has_issue_label epic; then
    if has_issue_label release && ! issue_comment_has_marker "$n" release-init-due; then
      release_doctrine_path=.ceremony/RELEASES.md
      # Ceremony dogfoods the action but owns doctrine at the repository root (#253).
      [ "$REPO" != heavy-duty/ceremony ] || release_doctrine_path=RELEASES.md
      refs="$(blocked_references <<<"$(jq -r '.body // ""' <<<"$ISSUE_JSON")")"
      cross_refs="$(blocked_cross_references <<<"$(jq -r '.body // ""' <<<"$ISSUE_JSON")")"
      reference_states "$n" states <<<"$refs"
      if [ "$(blocked_decision "$refs" "$states" "$cross_refs")" = READY ]; then
        ensure_comment "$n" release-init-due \
          "This release epic's declared gate is open. Release initialization is due:

1. Mint the window's members.
2. Graph hard dependencies and same-file clusters.
3. Write ordered waves, the \`## Members\` record, and the progress task list.
4. Ask the operator to bless the order, then open the first wave.
5. Ship the release, close this epic, and trigger the next window.

See \`$release_doctrine_path\`. The operator blessing the order is the one step this chain never automates."
        log "#$n: release-init due"
      fi
    fi
    refs="$(epic_references <<<"$(jq -r '.body // ""' <<<"$ISSUE_JSON")")"
    reference_states "$n" states <<<"$refs"
    if [ "$(epic_decision "$refs" "$states")" = NUDGE ]; then
      ensure_comment "$n" epic-complete \
        "Every issue referenced by this epic's task list is closed. Please close the epic or extend its task list."
      log "#$n: completed epic nudged"
    fi
  fi

  # ---- the operator-owned work nudge (#491) -------------------------------
  # The body contract carries the evidence surface, command or observation,
  # and wake condition. The machine deliberately parses none of that prose:
  # the link is the payload, and the operator judges what the issue says is
  # owed. It has no marker; its own comment is activity and self-rate-limits
  # the rule to one nudge per seven quiet days.
  if has_issue_label operator \
    && [ "$(ruling_nudge_decision "$NOW" "$operator_age")" = NUDGE ]; then
    local operator_quiet_days=$(((NOW - operator_age) / 86400))
    run gh issue comment "$n" -R "$REPO" --body "@$OPERATOR — this \`operator\` item has had no comment for ${operator_quiet_days} days: https://github.com/$REPO/issues/$n

The operator-owned work and its wake condition are still owed. Read the
issue's evidence surface and command or observation, perform the work and
record the evidence, or say what is still outstanding. The sweep never
judges that prose; the link is the payload.

*This nudge is comment-only and carries no idempotency marker on purpose: the comment itself is activity, so posting it resets the 7-day window and the rule self-rate-limits to one nudge per 7 quiet days. Do not add a marker.*" >/dev/null
    log "#$n: operator work nudge (${operator_quiet_days}d quiet — operator owes the wake condition)"
  fi

  if has_issue_label set-aside; then
    [ -n "${assignees:-}" ] || assignees="$(jq '.assignees | length' <<<"$ISSUE_JSON")"
    reconcile_set_aside "$n" "$concluded_queue_state" "$assignees" "$attention_suppression"
  fi

  # The flag composes with every build queue state, but requires an assignee.
  # The claimed diagnostic takes precedence so one board bug draws one
  # comment (#232 D5); the shared helper still logs the suppression.
  if [ "$attention_active" = true ] && has_issue_label attention; then
    [ -n "${assignees:-}" ] || assignees="$(jq '.assignees | length' <<<"$ISSUE_JSON")"
    reconcile_attention "$n" issue "$assignees" "$attention_suppression"
  fi

  # ---- the two board flags (#293), on any queue state ----
  # After the queue branches for the same reason the ruling block is: both
  # compose with every queue state, and FLAG_CONFLICT's early return still
  # short-circuits them, because a board lying about its queue state is
  # repaired before anything is derived from it.
  reconcile_board_flags "$n" "$concluded_queue_state"

  # ---- the ruling invariants (#52), on any queue state ----
  # The flag composes with the queue labels (#50 D8), so this runs after the
  # queue branches rather than inside one of them. The FLAG_CONFLICT return
  # above still short-circuits it on purpose: a board lying about its queue
  # state is repaired by triage before anything else is derived from it.
  if has_issue_label needs-ruling; then
    # An already-applied stale comes off: waiting on a human is legitimately
    # quiet (#50 D10), and nothing on the issue side ever puts stale back.
    if has_issue_label stale; then
      run gh issue edit "$n" -R "$REPO" --remove-label stale >/dev/null
      log "#$n: unstale (a ruling is pending)"
    fi
    # The ruling clock reads comments only (#284 D1), skips the flag-setter's
    # and floors at the current `labeled` event (#534 D1/D2). The reclaim
    # clock (`age`) must never reach this call, and no read happens here:
    # `ruling_age` was taken at the top of the pass, under the same label
    # gate and before any branch or nudge could post. Reading it here instead
    # would date the item by the operator nudge and the board flags above.
    reconcile_ruling "$n" "$ruling_age" "$NOW" issue
  fi
}

reconcile_set_aside() { # $1 issue, $2 queue state, $3 assignees, $4 suppression
  # Comment-only (#662): the fleet's engine owns the label, so the sweep never
  # sets, clears or retargets it, and never touches the claim on its account.
  #
  # Fails soft, like ruling_flag_row and offsite_timeline: an unreadable read
  # skips only this decision, never the issue's whole pass — a reminder is not
  # worth dropping a reclaim or a repair staged above it.
  #
  # The claim clock's reads (issue_activity_at) are not reused: that one body
  # serves three clocks and returns an epoch from inside guarded_read's
  # command substitution, so its payloads never reach this scope. Two reads,
  # on set-aside issues only.
  local n="$1" verdict events newest_event labeled_at labeled_epoch comments marker
  local newest="" reminders
  local reminder_marker='<!-- issueflow:set-aside-reminder -->'
  verdict="$(set_aside_decision "$2" "$3")"
  if [ "$verdict" = LEFTOVER ] && [ -n "$4" ]; then
    log "#$n: set-aside leftover detected; comment suppressed by $4 precedence"
    return 0
  fi
  if ! guarded_read events gh api --paginate "repos/$REPO/issues/$n/timeline?per_page=100" \
    --jq '.[] | select((.event == "labeled" or .event == "unlabeled") and .label.name == "set-aside")
          | [.created_at, .event] | @tsv'; then
    log "#$n: set-aside timeline unreadable — no verdict invented this pass: $(read_failure_reason "$READ_FAILURE_STDERR")"
    return 0
  fi
  if [ -z "$events" ]; then
    log "#$n: set-aside has no visible labeled event — no verdict invented this pass"
    return 0
  fi
  newest_event="$(sort <<<"$events" | tail -n1)"
  if [ "$(cut -f2 <<<"$newest_event")" != labeled ]; then
    # The label came off between the issue read and this one.
    log "#$n: set-aside was removed after this pass read the issue — nothing posted"
    return 0
  fi
  labeled_at="$(cut -f1 <<<"$newest_event")"
  labeled_epoch="$(date -d "$labeled_at" +%s)"
  if ! guarded_read comments gh api --paginate "repos/$REPO/issues/$n/comments?per_page=100" \
    --jq '.[] | [.created_at, ((.body // "") | gsub("\n"; " "))] | @tsv'; then
    log "#$n: set-aside comments unreadable — no verdict invented this pass: $(read_failure_reason "$READ_FAILURE_STDERR")"
    return 0
  fi

  if [ "$verdict" = LEFTOVER ]; then
    # Once per `labeled` event: a re-set flag that is again a leftover is a
    # new board bug, and the same one is never repeated on a 15-minute cron.
    marker="<!-- issueflow:set-aside-leftover-$labeled_epoch -->"
    grep -qF "$marker" <<<"$comments" && return 0
    run gh issue comment "$n" -R "$REPO" --body "$marker
This issue carries \`set-aside\`, but it is not a \`claimed\` issue with an assignee, so there is no reserved claim for the flag to hold. The fleet engine that set it should clear it. The sweep never removes this label or changes the claim; it says so once." >/dev/null
    log "#$n: set-aside leftover — commented; no label or assignee changed"
    return 0
  fi

  reminders="$(grep -F "$reminder_marker" <<<"$comments" | cut -f1)" || true
  [ -z "$reminders" ] || newest="$(date -d "$(sort <<<"$reminders" | tail -n1)" +%s)"
  [ "$(set_aside_reminder_decision "$NOW" "$labeled_epoch" "$newest")" = NUDGE ] || return 0
  local days=$(((NOW - labeled_epoch) / 86400)) assignee
  assignee="$(jq -r '.assignees[0].login' <<<"$ISSUE_JSON")"
  # The operator is addressed, not the assignee: only the operator can resume
  # or cancel a set-aside claim. The assignee is named without a mention.
  run gh issue comment "$n" -R "$REPO" --body "$reminder_marker
@$OPERATOR — this claim has carried \`set-aside\` for ${days} days: https://github.com/$REPO/issues/$n

It is still reserved to its assignee, \`$assignee\`, and its claim clock stays paused. Resume it or cancel it when it should move; leave it set aside if it should wait.

*Comment-only: the sweep never clears \`set-aside\` or changes the claim. It reminds at most once every 7 days.*" >/dev/null
  log "#$n: set-aside reminder (${days}d since set aside — still reserved to $assignee)"
}

reconcile_opened_issue() {
  local n="$1" author triage=false labels remove="" label
  # Failures return 1 explicitly: reconcile_opened_issues calls this under
  # `if !`, where errexit is off, and an unread issue must not fall through
  # to the stand-down below as if it were a pull request (#652).
  ISSUE_JSON="$(gh api "repos/$REPO/issues/$n")" || return 1
  jq -e 'type == "object"' <<<"$ISSUE_JSON" >/dev/null 2>&1 || return 1
  # The stand-downs return 0 explicitly: a bare return carries the failed
  # test's status, which under execution is live `set -e` — and it killed the
  # run on every triage-authored mint, before one issue was reconciled (#91).
  jq -e 'has("pull_request") | not' <<<"$ISSUE_JSON" >/dev/null || return 0
  author="$(jq -r '.user.login' <<<"$ISSUE_JSON")"
  is_triage_actor "$author" && triage=true
  labels="$(jq -r '.labels[].name' <<<"$ISSUE_JSON")"
  [ "$(author_decision "$triage" <<<"$labels")" = ADD_NEEDS_TRIAGE ] || return 0
  for label in epic "${QUEUE_LABELS[@]}"; do
    grep -qxF "$label" <<<"$labels" && remove="$remove,$label"
  done
  remove="${remove#,}"
  if [ -n "$remove" ]; then
    run gh issue edit "$n" -R "$REPO" --add-label needs-triage --remove-label "$remove" >/dev/null || return 1
  else
    run gh issue edit "$n" -R "$REPO" --add-label needs-triage >/dev/null || return 1
  fi
  log "#$n: needs-triage (opened by $author)"
}

closed_claim_release_marker() { # $1 issue
  printf 'closed-claim-release-%s\n' "$1"
}

reconcile_closed_issue() { # recently updated closed issue payload is current
  local n="$1" label remove="" owners released
  for label in "${QUEUE_LABELS[@]}"; do
    has_issue_label "$label" && remove="${remove:+$remove,}$label"
  done
  [ -n "$remove" ] || return 0
  issue_comment_has_marker "$n" "$(closed_claim_release_marker "$n")" && return 0

  owners="$(jq -r '[.assignees[].login] | join(",")' <<<"$ISSUE_JSON")"
  released="$(jq -r '[.assignees[].login | "@" + .] | if length == 0 then "none" else join(", ") end' <<<"$ISSUE_JSON")"
  # `attention` is a demand for the assigned builder. Closing the issue
  # releases that builder, so carrying the demand would create an impossible
  # parked-for state (#175 D4).
  has_issue_label attention && remove="$remove,attention"
  has_issue_label builder && remove="$remove,builder"
  ensure_comment "$n" "$(closed_claim_release_marker "$n")" \
    "This issue closed while it still carried build-queue bookkeeping. The claim is released; released assignee(s): $released. The sweep is clearing the queue label, every assignee, and any \`attention\`."
  if [ -n "$owners" ]; then
    run gh issue edit "$n" -R "$REPO" --remove-assignee "$owners" \
      --remove-label "$remove" >/dev/null
  else
    run gh issue edit "$n" -R "$REPO" --remove-label "$remove" >/dev/null
  fi
  log "#$n: closed issue queue bookkeeping cleared; claim released"
}

reconcile_issue_pass() { # $1 = issue, $2 = open|closed (default open)
  # The subshell is #91's resilience: one unreadable or broken issue must not
  # take the sweep down. What it is NOT is an errexit boundary — a command
  # whose status is tested by `||` runs with errexit suppressed, and the
  # suppression extends through the whole subshell body, so the handler below
  # is what disables the errexit that would have caught a failed read (#247
  # D2). Removing it would revive errexit and lose #91. Explicit per-read
  # checks are the mechanism instead, and each one exits with ISSUEFLOW_SKIP.
  #
  # What the subshell IS, since #247's first round, is the PRE-COMMIT
  # boundary: the staged effects live in it, so ending it before the commit —
  # by a skip, or by a crash — discards them whole and the board never hears
  # of the pass. That is the half of #247 D1 this file still owes absolutely.
  # It is not a promise about the commit itself: commit_staged_effects applies
  # writes one by one and continues past a failure, so a pass that reaches it
  # can land partially. Prevented is exactly what that is not — #519 D4 asks
  # for it to be reported, which is what ISSUEFLOW_WRITE_FAILED and the tail
  # below are for.
  local n="$1" mode="${2:-open}" status=0
  (
    # Everything below stages rather than acts, and commits at the bottom —
    # so a skip taken at any read, and a crash at any statement, leaves the
    # issue exactly as it was (D1). `|| exit $?` keeps a crash's status the
    # subshell's own, as it was when reconcile_issue was the last command
    # here: the commit must not overwrite it, and must not run under it.
    STAGING=true
    guarded_read ISSUE_JSON gh api "repos/$REPO/issues/$n" \
      || skip_issue "$n" "could not read the issue: $(read_failure_reason "$READ_FAILURE_STDERR")"
    issue_payload_valid "$n" <<<"$ISSUE_JSON" \
      || skip_issue "$n" "the issue read answered a payload that is not issue #$n carrying a label array"
    jq -e 'has("pull_request") | not' <<<"$ISSUE_JSON" >/dev/null || exit 0
    ISSUE_LABELS="$(jq -r '.labels[].name' <<<"$ISSUE_JSON")"
    if [ "$mode" = closed ]; then
      # The bounded list only nominates a candidate. Its current issue read
      # decides: a reopen between those reads must not release a live claim.
      jq -e '.state == "closed"' <<<"$ISSUE_JSON" >/dev/null || exit 0
      reconcile_closed_issue "$n" || exit $?
    else
      reconcile_issue "$n" || exit $?
    fi
    commit_staged_effects "$n"
  ) || status=$?
  if [ "$status" -eq "$ISSUEFLOW_SKIP" ]; then
    SKIPPED_COUNT=$((SKIPPED_COUNT + 1))
    SKIPPED_ISSUES="${SKIPPED_ISSUES:+$SKIPPED_ISSUES }#$n"
  elif [ "$status" -eq "$ISSUEFLOW_WRITE_FAILED" ]; then
    # The act and the per-issue count are already named, in staging order,
    # by the commit inside the subshell — which is where the argv lives and
    # the only place it can be. What crosses the boundary is the one fact
    # main needs for the tail: this issue lost a write. The status is a
    # third distinguished one, so neither the skip counter nor the crash
    # line below fires, and both keep their existing text (#519 D2).
    LOST_COUNT=$((LOST_COUNT + 1))
    LOST_ISSUES="${LOST_ISSUES:+$LOST_ISSUES }#$n"
  elif [ "$status" -ne 0 ]; then
    # Byte-identical, and still owed: a skip is deliberate, a crash is not,
    # and folding the two together would hide one behind the other (D4).
    log "#$n: reconcile failed — continuing with the remaining issues"
  fi
}

# opened_rule_settled → SETTLED | OPEN — the issue's timeline events (a JSON
# array) on stdin, the triage actors loaded. The opened-issue rule is not
# idempotent: it adds needs-triage whenever the label is absent and strips the
# queue labels with it. An `issues: opened` event fires it once; a driver with
# no event names "issues opened since my last pass", and an overlapping or
# repeated window would fire it again — re-adding needs-triage over triage's
# `ready`. So for that driver the rule stands down once the issue's history
# shows it already happened (a needs-triage label event) or triage already
# acted (a queue label set by a triage actor) (#652).
opened_rule_settled() {
  local actors
  actors="$(printf '%s\n' ${TRIAGE_ACTORS[@]+"${TRIAGE_ACTORS[@]}"} | jq -R . | jq -s .)"
  jq -r --argjson actors "$actors" '
    [ .[]? | select(.event == "labeled")
      | select(.label.name == "needs-triage"
               or ((.label.name | IN("epic", "ready", "claimed", "blocked"))
                   and ((.actor.login // "") | IN($actors[])))) ]
    | if length > 0 then "SETTLED" else "OPEN" end'
}

# reconcile_opened_issues N... — the opened-issue rule for issues a driver
# with no event names, each behind opened_rule_settled. An issue whose check
# did not complete (an unreadable timeline, a failed edit) is counted in
# OPENED_INCOMPLETE and the pass exits 1 after the rest of the board: the
# driver then holds its window, so the next pass names the issue again. A
# skip that exited 0 would let the window move past it, and the issue would
# never be triaged.
OPENED_INCOMPLETE=0
reconcile_opened_issues() {
  local opened opened_timeline settled
  for opened in "$@"; do
    if ! guarded_read opened_timeline gh api --paginate \
        "repos/$REPO/issues/$opened/timeline?per_page=100"; then
      log "#$opened: opened-issue check incomplete — the timeline was unreadable: $(read_failure_reason "$READ_FAILURE_STDERR")"
      OPENED_INCOMPLETE=$((OPENED_INCOMPLETE + 1))
      continue
    fi
    if ! settled="$(jq -s 'add // []' <<<"$opened_timeline" | opened_rule_settled)"; then
      log "#$opened: opened-issue check incomplete — the timeline did not parse"
      OPENED_INCOMPLETE=$((OPENED_INCOMPLETE + 1))
      continue
    fi
    if [ "$settled" = SETTLED ]; then
      log "#$opened: opened-issue check already settled — triage has seen it"
      continue
    fi
    if ! reconcile_opened_issue "$opened"; then
      log "#$opened: opened-issue check incomplete — the edit failed"
      OPENED_INCOMPLETE=$((OPENED_INCOMPLETE + 1))
    fi
  done
}

# issue_in_scope N → 0 when this pass reconciles issue N (#652). ISSUE_NUMBERS
# unset is the whole board, as every Actions sweep has always been; set, it is
# the blank-separated issues ceremony-maintain nominated, and set but empty is
# none. The board itself is still read whole either way: the board flags and
# the window are decided over every open issue, and a partial read would be a
# second, smaller board.
issue_in_scope() {
  [ -n "${ISSUE_NUMBERS+x}" ] || return 0
  case " $(tr '\n\t' '  ' <<<"$ISSUE_NUMBERS") " in
    *" $1 "*) return 0 ;;
  esac
  return 1
}

main() {
  local owner name
  REPO="${REPO:?set REPO to owner/name}"
  LABELS_CONF="${LABELS_CONF:-.github/labels.conf}"
  load_issueflow_config "$LABELS_CONF"
  PLANNING="$(conf_planning "$LABELS_CONF")" || return 2
  if [ "${EVENT_NAME:-}" = issues ] && [ "${EVENT_ACTION:-}" = opened ]; then
    reconcile_opened_issue "${EVENT_ISSUE:?set EVENT_ISSUE for issues:opened}"
  fi
  # The same opened-issue rule for a driver with no event (#652):
  # ceremony-maintain names the issues created since its last pass, the
  # window an `issues: opened` run would have seen.
  local -a opened_issues=()
  read -r -a opened_issues <<<"${OPENED_ISSUES:-}"
  reconcile_opened_issues ${opened_issues[@]+"${opened_issues[@]}"}
  owner="${REPO%%/*}"
  name="${REPO#*/}"
  # crew#321 released a live claim because the open side read only closing
  # links while the merged side parsed Refs bodies. One parser now supplies
  # the local body references on both sides, so transition and reclaim agree.
  # The head's check state rides this query rather than a second one (#440
  # D2): the sub-selection below adds no request, and every open PR is
  # already paged through here for the PR->issue mapping. What it selects is
  # the CONTEXTS array and never `statusCheckRollup { state }`, which is a
  # different classifier — one enum, without #136's newest-entry collapse,
  # #139's CANCELLED carve-out or #208's self-workflow exclusion. The tripwire
  # must not contradict the board it reads, so it grades with the same
  # lib/checks.sh that decides blocker:ci-red.
  #
  # `commits(last: 1)` is the PR head and never a merge commit (D5) — the
  # commit blocker:ci-red is decided at, and the only one a builder can act
  # on. The jq below renames GraphQL's nested workflow name to the flat
  # `workflowName` that gh's own rollup emits, because the classifier's input
  # contract is that shape and moving the classifier to a lib did not change
  # it. An absent commit reaches the classifier as `{}`, i.e. UNREADABLE.
  OPEN_PR_ISSUES="$(gh api graphql --paginate -f owner="$owner" -f name="$name" -f query='
    query($owner: String!, $name: String!, $endCursor: String) {
      repository(owner: $owner, name: $name) {
        pullRequests(first: 100, states: OPEN, after: $endCursor) {
          nodes {
            body
            closingIssuesReferences(first: 100) { nodes { number } }
            commits(last: 1) { nodes { commit { statusCheckRollup {
              contexts(first: 100) { nodes {
                __typename
                ... on CheckRun {
                  name status conclusion startedAt completedAt
                  checkSuite { workflowRun { workflow { name } } }
                }
                ... on StatusContext { context state createdAt }
              } }
            } } } }
          }
          pageInfo { hasNextPage endCursor }
        }
      }
    }' --jq '.data.repository.pullRequests.nodes[]
      | ((.commits.nodes[0].commit // null) as $commit
          | if $commit == null then "{}"
            else { statusCheckRollup:
                     [ ($commit.statusCheckRollup.contexts.nodes // [])[]
                       | . + { workflowName:
                                 (.checkSuite.workflowRun.workflow.name // "") }
                       | del(.checkSuite) ] } | tojson
            end
          # Concatenated where its neighbours use @tsv, because this field
          # is JSON TEXT and @tsv escapes backslashes a second time: a check
          # named `say "hi"` arrives as `\\"`, jq refuses it, and the head
          # lands on the empty string — the sixth state again, by a second
          # route. tojson has already escaped every tab and newline inside
          # the value, so the record is still exactly two tab-separated
          # fields and nothing downstream changes.
          | "ROLLUP\t" + .),
        (.closingIssuesReferences.nodes[].number
          | ["CLOSING", tostring] | @tsv),
        ((.body // "") | split("\n")[] | ["BODY", .] | @tsv)' \
    | open_pr_issues)"
  local n tail_line issue_numbers board_json closed_json closed_numbers closed_since repo_labels release_numbers rn window_records
  local rc release_body window_rendered="" blocker_graph graph_releasing shape_board_records
  local graph_red_heads
  # The pre-loop region NAMES THE STAGE IT DIED IN before the status
  # propagates (#364 D8). Both runs of the 2026-08-10T04:24Z class emitted
  # `jq: error: writing output failed: Broken pipe` and an exit code after 61
  # seconds of work, and nothing else — no line placed the death above a loop
  # that had never started, so a third occurrence would have been equally
  # unreadable. Every stage below REPORTS AND RE-RAISES: it names itself and
  # then returns THE STATUS THE STAGE ACTUALLY FAILED WITH, never a generic
  # one, so the run dies exactly as it died before and `jq`'s own exit code
  # still reaches the job. A failure is never converted into a success, and a
  # healthy run prints none of it (#364 D9). The board read above keeps its
  # own `return 1` — it is the stage that already named itself, and its status
  # is pinned by #257's cases.
  SKIPPED_COUNT=0
  SKIPPED_ISSUES=""
  if ! guarded_read repo_labels gh api --paginate \
      "repos/$REPO/labels?per_page=100"; then
    log "could not read the repository taxonomy: $(read_failure_reason "$READ_FAILURE_STDERR")"
    return 1
  fi
  if jq -e '.[] | select(.name == "builder")' <<<"$repo_labels" >/dev/null; then
    BUILDER_LABEL_AVAILABLE=true
  else
    BUILDER_LABEL_AVAILABLE=false
    log "builder label is absent; owner-class derivation skipped for this pass — an operator installs the row with workflow_dispatch bootstrap=yes"
  fi

  closed_since="$(date -u -d "@$((NOW - 7 * 24 * 3600))" +%Y-%m-%dT%H:%M:%SZ)"
  if ! guarded_read closed_json gh api --paginate \
      "repos/$REPO/issues?state=closed&since=$closed_since&per_page=100"; then
    log "could not read recently updated closed issues: $(read_failure_reason "$READ_FAILURE_STDERR")"
    return 1
  fi
  closed_numbers="$(jq -r '.[] | select(has("pull_request") | not) | .number' <<<"$closed_json")"
  while IFS= read -r n; do
    [ -n "$n" ] && issue_in_scope "$n" && reconcile_issue_pass "$n" closed
  done <<<"$closed_numbers"

  # A command substitution in a for list suppresses errexit. Capture and
  # check the board read before entering the loop, or a 504 (including one
  # after partial pagination) reports a full pass over a truncated board
  # (#257).
  #
  # The read answers the whole payload rather than a projection of it because
  # the two board flags (#293) are decided over the WHOLE board — every open
  # issue's labels and title, and every open `release` issue's body. One read
  # supplies all of it; a second pagination for the same rows would be a
  # second board, free to disagree with this one mid-sweep.
  if ! guarded_read board_json gh api --paginate \
      "repos/$REPO/issues?state=open&per_page=100"; then
    log "could not read the issue board: $(read_failure_reason "$READ_FAILURE_STDERR")"
    return 1
  fi
  BOARD_RECORDS="$(jq -r '.[] | select(has("pull_request") | not)
    | [(.number | tostring), ((.labels // []) | map(.name) | join(",")), (.title // "")]
    | @tsv' \
    <<<"$board_json")"
  issue_numbers="$(cut -f1 <<<"$BOARD_RECORDS")"
  # A standing window is an open `release`-labeled issue whose MEMBERSHIP
  # RECORD still holds an OPEN member (#292 D1 as #343 D3 re-reads it). The
  # board read IS the open set, so membership decides openness with no extra
  # call — and an all-closed record is exactly the emptied window the
  # release's own `blocked` -> `ready` promotion answers, which is why a
  # `ready` release leaves the flag dormant rather than flagging the whole
  # board.
  #
  # The record is read by heading, so each body must reach the parse with its
  # LINE STRUCTURE INTACT: the flattened `number<TAB>body` record this loop
  # carried before could not hold one, which is why the body is taken from
  # the board payload per release issue rather than projected into a TSV
  # column (#343 D2). It is the same board read either way — the payload is
  # already in hand, and a second pagination would be a second board.
  release_numbers="$(jq -r '.[] | select(has("pull_request") | not)
    | select((.labels // []) | map(.name) | index("release"))
    | .number' <<<"$board_json")"
  WINDOW_CARRIERS=""
  WINDOW_MEMBERS=""
  if [ -n "$issue_numbers" ]; then
    # THE BODY IS FED FROM A VARIABLE, NEVER A PIPE (#364 D1).
    # `membership_references` ends the record at its terminating heading with
    # an awk `exit`, which is what bounds it (#349 D8) and is kept (#364 D2) —
    # but that `exit` closes the parser's stdin while its writer is still
    # writing. Past the pipe buffer plus whatever the reader consumed before
    # honouring the `exit`, `jq` blocked on a pipe with no reader, took EPIPE,
    # and `pipefail` failed the substitution: the hourly sweep died at exit 2
    # having reconciled nothing, every issue-side duty off the air with it.
    # The threshold is the runner's `jq` and `mawk` read-ahead rather than
    # anything this repo holds, so no body size is the thing to fix. A
    # herestring is a temporary file: the parser's `exit` closes nothing a
    # writer is holding, and no body length can reach it. #343 D2's reason
    # survives intact — a herestring delivers the line structure the parse
    # reads by heading exactly as the pipe did.
    window_records="$(
      while IFS= read -r rn; do
        [ -n "$rn" ] || continue
        release_body="$(jq -r --argjson n "$rn" '.[] | select(has("pull_request") | not)
          | select(.number == $n) | .body // ""' <<<"$board_json")" || {
          rc=$?
          emit "the membership parse: could not take release #$rn's body from the board payload" >&2
          exit "$rc"
        }
        # An iteration's failure leaves the loop rather than waiting to be the
        # last one. A command substitution does not inherit errexit
        # (`inherit_errexit` is off by default), so the loop's status is only
        # its FINAL iteration's: a death on an earlier release issue would
        # otherwise be swallowed and the sweep would run on a short window
        # record, reporting success over a board half-read — the direction
        # #257 ruled against and #364 D4 refuses to reinstate here.
        release_window_members "$rn" "$issue_numbers" <<<"$release_body" || {
          rc=$?
          emit "the membership parse: release #$rn's membership record did not parse" >&2
          exit "$rc"
        }
      done <<<"$release_numbers"
    )" || {
      rc=$?
      log "could not parse the release window membership"
      return "$rc"
    }
    # One record per parsed non-self member keeps the carrier decision and
    # its WINDOW_MEMBERS contribution coupled to the extracted function.
    WINDOW_CARRIERS="$(cut -f1 <<<"$window_records" | awk 'NF' | sort -nu)"
    WINDOW_MEMBERS="$(cut -f2 <<<"$window_records" | awk 'NF' | sort -nu)"
  fi
  if [ -n "$WINDOW_CARRIERS" ]; then
    window_rendered="$(window_state "$WINDOW_CARRIERS")" || {
      rc=$?
      log "could not compute the board flags: the window state"
      return "$rc"
    }
  fi
  COLLISION_FLAGS="$(collision_key_index <<<"$BOARD_RECORDS" | collision_flags)" || {
    rc=$?
    log "could not compute the board flags: the collision index"
    return "$rc"
  }
  WINDOW_FLAGS="$(window_flags "$WINDOW_MEMBERS" "$WINDOW_CARRIERS" <<<"$BOARD_RECORDS" \
    | awk -v state="$window_rendered" 'NF { print $1 "\t" state }')" || {
    rc=$?
    log "could not compute the board flags: the window flags"
    return "$rc"
  }
  blocker_graph="$(blocker_graph_records "$issue_numbers" <<<"$board_json" \
    | sort -t $'\t' -k1,1n -k2,2n)" || {
    rc=$?
    log "could not compute the board flags: the blocker graph"
    return "$rc"
  }
  graph_releasing="$(blocker_graph_releasing_issues "$issue_numbers" <<<"$board_json" \
    | sort -nu)" || {
    rc=$?
    log "could not compute the board flags: the releasing graph members"
    return "$rc"
  }
  shape_board_records="$(sort -t $'\t' -k1,1n <<<"$BOARD_RECORDS")"
  # The red-head set is derived from the open-PR records this pass already
  # holds — no read of its own (#440 D2).
  graph_red_heads="$(issues_with_failing_head <<<"${OPEN_PR_ISSUES:-}")" || {
    rc=$?
    log "could not compute the board flags: the failing open PR heads"
    return "$rc"
  }
  SHAPE_FLAGS="$(board_shape_flags "$GRAPH_DEEP_THRESHOLD" "$blocker_graph" "$graph_releasing" \
    "$GRAPH_STALLED_THRESHOLD" "$graph_red_heads" \
    <<<"$shape_board_records")" || {
    rc=$?
    log "could not compute the board flags: the graph shapes"
    return "$rc"
  }
  if [ -z "$issue_numbers" ]; then
    log "no open issues."
  else
    while IFS= read -r n; do
      [ -n "$n" ] && issue_in_scope "$n" && reconcile_issue_pass "$n"
    done <<<"$issue_numbers"
  fi
  log "reconciled."
  # The job stays green (D7): an hourly sweep over a hundred-issue board meets
  # transient 504s as a matter of course, and reddening the whole run for one
  # skipped issue trains consumers to ignore red — the outcome #95 and #101
  # both steered away from on the PR surface. This line is what buys back the
  # auditability that costs.
  tail_line="$(skipped_tail "$SKIPPED_COUNT" "$SKIPPED_ISSUES")"
  [ -z "$tail_line" ] || log "$tail_line"
  # The same for a pass that reached the board and lost a write (#519 D2).
  # The exit status is untouched by it: D1 preserves #95 and #101 whole, and
  # this issue is about the report and never about the code the job exits
  # with. A separate line rather than a clause on the one above, because the
  # two facts are independent and a pass can carry both.
  tail_line="$(lost_writes_tail "$LOST_COUNT" "$LOST_ISSUES")"
  [ -z "$tail_line" ] || log "$tail_line"
  if [ "$OPENED_INCOMPLETE" -gt 0 ]; then
    log "$OPENED_INCOMPLETE opened-issue check(s) incomplete — exit 1, so the driver names them again"
    return 1
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then main "$@"; fi
