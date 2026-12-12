#!/usr/bin/env bash
# lib/ready-ci.sh — under ci=ready, has CI actually run at this head since it
# was marked ready, and passed (#645)? Sourced by labels-reconcile and
# bin/ceremony-merge-gate; pure (jq over one GraphQL payload).
#
# Under ci=ready the check rollup can read green before CI has said anything.
# Right after a pull request is marked ready, the rollup holds the draft run's
# SKIPPED jobs beside the guards' SUCCESS, and lib/checks.sh counts SKIPPED as
# passing. A queued run has no start time and loses the newest-per-check
# collapse to those entries. Nothing else stands between that head and the
# merge: the fleet runs no branch protection, so the sweep's state and the
# merge gate are the gate. So under ci=ready the head is graded by its check
# suites, one per workflow file, the way crew's engine grades it:
#
#   - CI is the default branch's covered workflows: every file under
#     .github/workflows on the default branch with a `pull_request` trigger
#     whose first line is not `# category: housekeeping`, `release`, `build`
#     or `deploy`. Read from the default branch, never from the head, so a
#     pull request cannot drop its own CI from the count. Suites are keyed by
#     the run's workflow FILE, never by its `name:` (two files may share a
#     name, and a CI workflow may be named like the housekeeping caller).
#     Suites of other Actions workflows are not CI (the housekeeping caller is
#     a pull_request_target workflow and is never covered). Suites of other
#     apps (third-party CI) count, and so do commit statuses.
#   - Only suites created at or after the newest ready moment (the newest
#     ReadyForReviewEvent or ReopenedEvent) count: a green suite from an
#     earlier ready moment at the same head is that moment's word, not this
#     one's. A pull request opened ready has no such event, and every suite at
#     the head counts.
#   - A workflow's NEWEST suite is its word; in a same-second tie the worse
#     grade wins (red, then pending, then notrun, then green).
#   - A suite is red if its own conclusion is FAILURE, STARTUP_FAILURE,
#     TIMED_OUT or CANCELLED, or any run in it ended other than SUCCESS,
#     SKIPPED, NEUTRAL (or the holds below); pending if it has not completed,
#     if it or a run asks ACTION_REQUIRED or is STALE, if a run has not
#     completed, if it completed with no runs and no conclusion, or if it has
#     more runs than one page holds (unknown holds); notrun if every run was
#     SKIPPED or NEUTRAL, or it completed with no runs at all (nothing ran);
#     green otherwise. A suite with no workflow run and no check runs is an
#     app's empty placeholder and no evidence. More than a page of suites is
#     unknown, and holds.
#   - A status context is pending on PENDING or EXPECTED, green on SUCCESS,
#     red on anything else.
#
# The head's word, in that order: moved (the payload's head is not the head
# graded) | red | pending (including an unreadable default branch) | missing
# (a covered workflow reported nothing since ready) | notrun | green | none
# (the default branch has no covered workflow, and nothing else reported).
#
# notrun is never a pass and never expires: CI exists and has not run on this
# head. missing is never a pass either: a workflow the default branch runs on
# pull requests did not report — a dropped trigger, a paths or branches
# filter, or a run still to be created. It holds, and after the grace the
# caller warns; a paths-filtered workflow that legitimately skipped is held
# too (under-merging is the safe side; the builder or the maintainer reads
# the warning). none is the repository with no PR CI: ready_ci_word holds it
# as pending for a grace, READY_CI_GRACE_SECONDS (900) from the head's newest
# ready moment, then reads it as noci, which proceeds to the ordinary state
# derivation with a visible warning — crew's rule (crew#1018, the operator's
# ruling).
READY_CI_GRACE_SECONDS="${READY_CI_GRACE_SECONDS:-900}"

# The query the caller sends, with owner, name and number as variables.
# shellcheck disable=SC2016,SC2034 # GraphQL variables, not shell; read by the sourcing script
READY_CI_QUERY='query($owner: String!, $name: String!, $number: Int!) {
  repository(owner: $owner, name: $name) {
    workflows: object(expression: "HEAD:.github/workflows") {
      ... on Tree { entries { path object { ... on Blob { text } } } }
    }
    pullRequest(number: $number) {
      createdAt
      timelineItems(last: 20, itemTypes: [READY_FOR_REVIEW_EVENT, REOPENED_EVENT]) {
        nodes { ... on ReadyForReviewEvent { createdAt } ... on ReopenedEvent { createdAt } } }
      commits(last: 1) { nodes { commit {
        oid
        checkSuites(last: 100) { totalCount nodes {
          status conclusion createdAt app { slug }
          workflowRun { file { path } workflow { name resourcePath } }
          checkRuns(first: 100, filterBy: {checkType: LATEST}) { totalCount nodes { status conclusion } }
        } }
        status { contexts { state } }
      } } }
    }
  } }'

ready_ci_grade() { # $1 = the head graded; payload on stdin → moved|red|pending|missing|notrun|green|none
  jq -r --arg head "$1" '
    def red_conclusion: . as $k | ["FAILURE", "STARTUP_FAILURE", "TIMED_OUT", "CANCELLED"] | index($k) != null;
    def hold_conclusion: . as $k | ["ACTION_REQUIRED", "STALE"] | index($k) != null;
    def pass_conclusion: . as $k | ["SUCCESS", "SKIPPED", "NEUTRAL"] | index($k) != null;
    def run_grade:
      (.conclusion // "") as $k
      | if .status != "COMPLETED" or $k == "" or ($k | hold_conclusion) then "pending"
        elif ($k | pass_conclusion) then (if $k == "SUCCESS" then "green" else "notrun" end)
        else "red" end;
    def suite_grade:
      (.conclusion // "") as $k
      | [.checkRuns.nodes[]? | run_grade] as $runs
      | ((.checkRuns.totalCount // 0) > ($runs | length)) as $truncated
      | if ($k | red_conclusion) or ($runs | index("red")) != null then "red"
        elif .status != "COMPLETED" or $truncated or ($k | hold_conclusion)
             or ($runs | index("pending")) != null then "pending"
        elif ($runs | length) == 0 then (if ($k | pass_conclusion) then "notrun" else "pending" end)
        elif ($runs | index("green")) != null then "green"
        else "notrun" end;
    def rank: {"red": 4, "pending": 3, "notrun": 2, "green": 1}[.];
    def status_grade:
      (.state // "") as $st
      | if $st == "PENDING" or $st == "EXPECTED" then "pending"
        elif $st == "SUCCESS" then "green"
        else "red" end;
    def first_line: (split("\n") | map(select(test("^\\s*$") | not)) | first // "");
    def pr_trigger:
      split("\n") | map(select(test("^\\s*#") | not))
      | any(.[]; test("(^|[\\s\\[,])pull_request(\\s*:|\\s*$|\\s*[,\\]])"));
    .data.repository as $repo
    | ($repo.pullRequest.commits.nodes[0].commit // {}) as $c
    | if ($c.oid // "") != $head then "moved"
      else
        # The covered workflow files, from the default branch; null when unread.
        (if ($repo.workflows.entries | type) == "array" then
           [ $repo.workflows.entries[]
             | select((.path // "") | test("\\.ya?ml$"))
             | select((.object.text // "") | pr_trigger)
             | select((.object.text // "") | first_line
                      | test("^#\\s*category:\\s*(housekeeping|release|build|deploy)\\s*$") | not)
             | .path ]
         else null end) as $covered
        | ([$repo.pullRequest.timelineItems.nodes[]?.createdAt // empty] | max // "") as $since
        | ($c.checkSuites // {}) as $cs
        | [ $cs.nodes[]?
            | select($since == "" or (.createdAt // "") >= $since)
            | (.workflowRun.file.path
               // (.workflowRun.workflow.resourcePath // "" | if . == "" then null
                   else ".github/workflows/" + (split("/") | last) end)) as $file
            | select($file != null or (.checkRuns.totalCount // 0) > 0)
            | select($file == null or ($covered // [] | index($file)) != null)
            | {key: ($file // ("app:" + (.app.slug // "?"))), at: (.createdAt // ""), grade: suite_grade} ] as $suites
        | ($suites | group_by(.key) | map(max_by([.at, (.grade | rank)]))) as $latest
        | ([($c.status // {}).contexts[]? | status_grade]) as $statuses
        | (($latest | map(.grade)) + $statuses) as $g
        | ($latest | map(.key)) as $reported
        | [($covered // [])[] | . as $p | select(($reported | index($p)) == null)] as $missing
        | if ($g | index("red")) != null then "red"
          elif $covered == null then "pending"
          elif (($cs.totalCount // 0) > ($cs.nodes // [] | length)) then "pending"
          elif ($g | index("pending")) != null then "pending"
          elif ($missing | length) > 0 then "missing"
          elif ($g | index("notrun")) != null then "notrun"
          elif ($g | index("green")) != null then "green"
          else "none" end
      end'
}

# ready_ci_since — payload on stdin → epoch of the newest ready moment, else
# of the pull request's opening; nothing when neither reads.
ready_ci_since() {
  jq -r '.data.repository.pullRequest
      | ([.timelineItems.nodes[]?.createdAt // empty] | max) // .createdAt // empty
      | if . == null or . == "" then empty else fromdateiso8601 end' 2>/dev/null || true
}

# ready_ci_word HEAD NOW — payload on stdin → green|red|pending|notrun|missing|
# missing-late|noci|moved. none becomes pending inside the grace and noci
# after it; missing becomes missing-late after it (still a hold: the caller
# warns). A ready moment that cannot be read never starts the grace's clock,
# so it holds. An unreadable or unparseable payload is pending.
ready_ci_word() {
  local payload grade since late=""
  payload="$(cat)"
  grade="$(ready_ci_grade "$1" <<<"$payload" 2>/dev/null)" || grade=pending
  grade="${grade:-pending}"
  case "$grade" in
    none | missing) ;;
    *) printf '%s\n' "$grade"; return 0 ;;
  esac
  since="$(ready_ci_since <<<"$payload")"
  if [ -n "$since" ] && [ $(($2 - since)) -ge "$READY_CI_GRACE_SECONDS" ]; then
    late=yes
  fi
  case "$grade:$late" in
    none:yes) echo noci ;;
    none:) echo pending ;;
    missing:yes) echo missing-late ;;
    missing:) echo missing ;;
  esac
}

# ready_ci_mergeable WORD — the one predicate both gates ask.
ready_ci_mergeable() { [ "$1" = green ] || [ "$1" = noci ]; }
