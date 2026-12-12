#!/usr/bin/env bash
# lib/ready-ci.sh — under ci=ready, has CI actually run at this head, and
# passed (#645)? Sourced by labels-reconcile; pure (jq over a payload).
#
# Under ci=ready the check rollup can read green before CI has said anything.
# Right after a pull request is marked ready, the rollup holds the draft run's
# SKIPPED jobs beside the guards' SUCCESS, and lib/checks.sh counts SKIPPED as
# passing because branch protection does. A queued run has no start time and
# loses the newest-per-check collapse to those SKIPPED entries. Nothing else
# stands between that head and the merge: the fleet runs no branch
# protection, so the sweep's state is the gate. So under ci=ready
# the head is graded by its check suites, one per workflow. This is the rule
# crew's engine applies (its ready-ci), so the two read one head alike:
#
#   - Only CI counts. A suite of $SELF_WORKFLOW (the housekeeping caller) is
#     never CI; its guards are graded by lib/checks.sh as before. A suite of
#     another app counts, and so does a commit status. A suite with no check
#     runs is no evidence (GitHub leaves an empty, queued suite per app).
#   - A workflow's NEWEST suite at the head is its word; inside it, the latest
#     attempt of each check run (the query asks checkType LATEST).
#   - A suite grades pending if it, or any run in it, has not completed; red if
#     any run ended other than SUCCESS, SKIPPED or NEUTRAL; notrun if every run
#     was SKIPPED or NEUTRAL (the draft run: it happened, nothing in it ran);
#     green otherwise. A status context grades pending on PENDING or EXPECTED,
#     green on SUCCESS, red on anything else.
#
# The head's word, in that order: moved (the payload's head is not the head
# graded) | pending | red | notrun (some CI suite ran nothing: all skipped or
# neutral) | none (no CI reported at all) | green (at least one completed CI
# run passed, and all else did).
#
# notrun is never a pass and never expires: CI exists here and has not run
# on this head. none is the repository with no PR CI (or a head every
# workflow's paths filter skipped): ready_ci_word holds it as pending for a
# grace, READY_CI_GRACE_SECONDS (900) from the head's newest ready moment,
# then reads it as noci, which proceeds to the ordinary state derivation
# with a visible warning that the repository runs no PR CI. That is crew's
# rule (crew#1018, the operator's ruling). No branch protection stands
# behind this grade; it is the gate.
READY_CI_GRACE_SECONDS="${READY_CI_GRACE_SECONDS:-900}"

# The query the caller sends, with owner, name and number as variables.
# shellcheck disable=SC2016,SC2034 # GraphQL variables, not shell; read by the sourcing script
READY_CI_QUERY='query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) { pullRequest(number: $number) {
    createdAt
    timelineItems(last: 20, itemTypes: [READY_FOR_REVIEW_EVENT, REOPENED_EVENT]) {
      nodes { ... on ReadyForReviewEvent { createdAt } ... on ReopenedEvent { createdAt } } }
    commits(last: 1) { nodes { commit {
      oid
      checkSuites(last: 100) { nodes {
        status createdAt app { slug } workflowRun { workflow { name } }
        checkRuns(first: 100, filterBy: {checkType: LATEST}) { totalCount nodes { status conclusion } }
      } }
      status { contexts { state } }
    } } }
  } } }'

ready_ci_grade() { # $1 = the head graded; payload on stdin → moved|pending|red|notrun|none|green
  jq -r --arg head "$1" --arg self "${SELF_WORKFLOW:-}" '
    def suite_grade:
      if any(.[]; .status != "COMPLETED") then "pending"
      elif any(.[]; (.conclusion // "") as $k | (["SUCCESS", "SKIPPED", "NEUTRAL"] | index($k)) == null) then "red"
      elif all(.[]; .conclusion == "SKIPPED" or .conclusion == "NEUTRAL") then "notrun"
      else "green" end;
    def status_grade:
      (.state // "") as $st
      | if $st == "PENDING" or $st == "EXPECTED" then "pending"
        elif $st == "SUCCESS" then "green"
        else "red" end;
    (.data.repository.pullRequest.commits.nodes[0].commit // {}) as $c
    | if ($c.oid // "") != $head then "moved"
      else
        [ $c.checkSuites.nodes[]?
          | select((.checkRuns.totalCount // 0) > 0)
          | (.workflowRun.workflow.name // null) as $wf
          | select($wf == null or $self == "" or $wf != $self)
          | {key: ($wf // ("app:" + (.app.slug // "?"))), at: (.createdAt // ""), done: (.status == "COMPLETED"),
             runs: [.checkRuns.nodes[]? | {status: (.status // ""), conclusion: (.conclusion // "")}]} ]
        | group_by(.key) | map(max_by(.at) | if .done then (.runs | suite_grade) else "pending" end) as $suites
        | ([($c.status // {}).contexts[]? | status_grade]) as $statuses
        | ($suites + $statuses) as $g
        | if ($g | index("pending")) != null then "pending"
          elif ($g | index("red")) != null then "red"
          elif ($g | index("notrun")) != null then "notrun"
          elif ($g | index("green")) != null then "green"
          else "none" end
      end'
}

# ready_ci_word HEAD NOW — payload on stdin → green|red|pending|notrun|noci|moved.
# none becomes pending inside the grace and noci after it; a ready moment
# that cannot be read never starts the grace's clock, so it holds. notrun
# passes through: it holds for as long as it stands.
ready_ci_word() {
  local payload grade since
  payload="$(cat)"
  grade="$(ready_ci_grade "$1" <<<"$payload" 2>/dev/null)" || grade=pending
  [ "$grade" = none ] || { printf '%s\n' "${grade:-pending}"; return 0; }
  since="$(jq -r '.data.repository.pullRequest
      | ([.timelineItems.nodes[]?.createdAt // empty] | max) // .createdAt // empty
      | if . == null or . == "" then empty else fromdateiso8601 end' <<<"$payload" 2>/dev/null)" || since=""
  if [ -n "$since" ] && [ $(($2 - since)) -ge "$READY_CI_GRACE_SECONDS" ]; then
    echo noci
  else
    echo pending
  fi
}
