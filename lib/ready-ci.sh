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
      createdAt updatedAt headRefOid
      labels(first: 100) { nodes { name } }
      waivers: timelineItems(last: 100, itemTypes: [LABELED_EVENT]) {
        nodes { ... on LabeledEvent { createdAt actor { __typename login } label { name } } } }
      pushes: timelineItems(last: 20, itemTypes: [HEAD_REF_FORCE_PUSHED_EVENT]) {
        nodes { ... on HeadRefForcePushedEvent { createdAt afterCommit { oid } } } }
      timelineItems(last: 20, itemTypes: [READY_FOR_REVIEW_EVENT, REOPENED_EVENT]) {
        nodes { ... on ReadyForReviewEvent { createdAt } ... on ReopenedEvent { createdAt } } }
      commits(last: 1) { nodes { commit {
        oid committedDate
        checkSuites(last: 100) { totalCount nodes {
          status conclusion createdAt app { slug }
          workflowRun { event file { path } workflow { name resourcePath } }
          checkRuns(first: 100, filterBy: {checkType: LATEST}) { totalCount nodes { status conclusion } }
        } }
        status { contexts { state } }
      } } }
    }
  } }'

# The waiver: the way out of a covered workflow that never reports (a paths
# or branches filter, a trigger the head's copy dropped). See ready_ci_grade.
READY_CI_WAIVER_LABEL="ci:waived"

# ready_ci_workflow_facts — one workflow file's text on stdin →
# "<category>\037<cover>\037<name>\037<bounded>" (a unit separator, so an
# empty field survives the read): its `# category:` (first non-blank line),
# whether it runs on pull requests (yes | no | unknown), its `name:`, and
# whether a ready moment starts a run of it: a pull-request trigger whose
# `types:` name ready_for_review (yes), none does (no), or types it cannot
# read (unknown, which the grade treats as yes: bounded by the ready moment).
# A UTF-8 byte-order mark on the first line is dropped before both readings.
# A line-oriented reading of the `on:` key, not a YAML parser: it takes the
# trigger names only where YAML puts them — the inline scalar, the items of
# an inline [list] or the keys of an inline {map}, or the keys and `- items`
# one level under a block `on:` (a column-0 sequence included) — so a branch,
# path or tag named pull_request is not a trigger. An alias (`on: *x`, an
# item `- *x`, a merge key `<<:`), an explicit `? key`, a block scalar or an
# unbalanced flow is unknown, which holds. A pull_request_target trigger
# covers unless its `types:` name none of reopened, synchronize or
# ready_for_review (a labeler on `opened` only never runs on a ready
# moment). Types are read as a one-line [list], a scalar, `- items` under
# the key (at its indent or deeper), or a one-line {types: ...} map as the
# trigger's value, in a block `on:` or an inline `on: {...}` alike; an alias, a block scalar or a multi-line or unbalanced
# flow is unread, and unread types cover. Empty types are the default.
ready_ci_workflow_facts() {
  # Bytes, not characters: the byte-order mark is three bytes in any locale
  # (gawk under a UTF-8 locale would read it as one character).
  LC_ALL=C awk '
    function trim(s) { sub(/^[ \t]+/, "", s); sub(/[ \t\r]+$/, "", s); return s }
    function unq(s) {
      s = trim(s)
      if (s ~ /^".*"$/ || s ~ /^\047.*\047$/) s = substr(s, 2, length(s) - 2)
      return s
    }
    function nocomment(l,    i, c, q, out) {
      q = ""; out = ""
      for (i = 1; i <= length(l); i++) {
        c = substr(l, i, 1)
        if (q == "") {
          if (c == "\"" || c == "\047") q = c
          else if (c == "#" && (i == 1 || substr(l, i - 1, 1) ~ /[ \t]/)) break
        } else if (c == q) q = ""
        out = out c
      }
      return out
    }
    function ind(l) { match(l, /^ */); return RLENGTH }
    function add(t) { t = unq(t); if (t != "") trig[t] = 1 }
    # The depth-1 items of a one-line flow v ([...] or {...}) into arr;
    # their count, or -1 when it does not balance on this line.
    function items(v, arr,    kind, cl, i, c, d, cur, n) {
      v = trim(v); kind = substr(v, 1, 1); cl = (kind == "[") ? "]" : "}"
      if (substr(v, length(v), 1) != cl) return -1
      v = substr(v, 2, length(v) - 2); d = 0; cur = ""; n = 0
      for (i = 1; i <= length(v); i++) {
        c = substr(v, i, 1)
        if (c == "[" || c == "{") d++
        else if (c == "]" || c == "}") d--
        if (d < 0) return -1
        if (c == "," && d == 0) { if (trim(cur) != "") arr[++n] = trim(cur); cur = "" } else cur = cur c
      }
      if (d != 0) return -1
      if (trim(cur) != "") arr[++n] = trim(cur)
      return n
    }
    function keyof(x,    k) { k = x; sub(/[ \t]*:.*$/, "", k); return unq(k) }
    function valof(x,    v) { if (x !~ /:/) return ""; v = x; sub(/^[^:]*:[ \t]*/, "", v); return trim(v) }
    function flow(v,    arr, n, j, k, kind) {
      kind = substr(trim(v), 1, 1)
      n = items(v, arr)
      if (n < 0) { unknown = 1; return }
      for (j = 1; j <= n; j++) {
        if (kind == "{") { k = keyof(arr[j]); add(k); childval(k, valof(arr[j])) }
        else if (arr[j] ~ /^[*&[{]/) unknown = 1
        else add(arr[j])
      }
    }
    # A types value v for trigger k: a one-line list or a scalar; anything
    # else (alias, block scalar, map, multi-line flow) is unread.
    function typesval(k, v,    arr, n, j) {
      if (v ~ /^&[^ \t]+/) { sub(/^&[^ \t]+[ \t]*/, "", v); v = trim(v) }
      typesset[k] = 1
      if (v == "") { intypes = 1; return }
      if (v ~ /^[*|>{]/) { unread[k] = 1; return }
      if (v ~ /^\[/) {
        n = items(v, arr)
        if (n < 0) { unread[k] = 1; return }
        for (j = 1; j <= n; j++) types[k] = types[k] " " unq(arr[j])
        return
      }
      types[k] = types[k] " " unq(v)
    }
    # The value written on the trigger key line itself.
    function childval(k, v,    arr, n, j) {
      if (v == "" || v ~ /^(\{\}|null|~)$/) return
      if (k != "pull_request" && k != "pull_request_target") return
      if (v ~ /^\{/) {
        n = items(v, arr)
        if (n < 0) { unread[k] = 1; return }
        for (j = 1; j <= n; j++) if (keyof(arr[j]) == "types") typesval(k, valof(arr[j]))
        intypes = 0
        return
      }
      unread[k] = 1
    }
    function istype(k, t,    n, j, ts, list) {
      list = types[k]; gsub(/[,"\047]/, " ", list); n = split(list, ts, /[ \t]+/)
      for (j = 1; j <= n; j++) if (ts[j] == t) return 1
      return 0
    }
    function hastypes(k,    list) { list = types[k]; gsub(/[ \t,"\047]/, "", list); return typesset[k] && list != "" }
    # Does trigger k run on a ready moment (yes | no | unknown) / on a PR head at all?
    function readies(k) {
      if (unread[k]) return "unknown"
      return (hastypes(k) && istype(k, "ready_for_review")) ? "yes" : "no"
    }
    function prtruns(k) {
      if (unread[k] || !hastypes(k)) return 1
      return istype(k, "ready_for_review") || istype(k, "synchronize") || istype(k, "reopened")
    }
    { raw = $0; if (NR == 1 && substr(raw, 1, 3) == "\357\273\277") raw = substr(raw, 4); sub(/\r$/, "", raw) }
    !catdone && raw !~ /^[ \t]*$/ {
      catdone = 1
      if (raw ~ /^#[ \t]*category:[ \t]*[a-z]+[ \t]*$/) { c = raw; sub(/^#[ \t]*category:[ \t]*/, "", c); category = trim(c) }
    }
    { line = nocomment(raw); sub(/[ \t]+$/, "", line) }
    line ~ /^[ \t]*$/ { next }
    ind(line) == 0 && line ~ /^\?/ { unknown = 1; inon = 0; next }
    ind(line) == 0 && line !~ /^-/ {
      inon = 0
      if (line ~ /^name[ \t]*:/ && name == "") { name = line; sub(/^name[ \t]*:[ \t]*/, "", name); name = unq(name) }
      if (line ~ /^(on|"on"|\047on\047|true)[ \t]*:/) {
        found = 1; v = line; sub(/^[^:]*:[ \t]*/, "", v); v = trim(v)
        if (v ~ /^&[^ \t]+/) sub(/^&[^ \t]+[ \t]*/, "", v)
        if (v == "") { inon = 1; child = -1; cur = ""; next }
        if (v ~ /^[*|>]/) { unknown = 1; next }
        if (v ~ /^[[{]/) flow(v); else add(v)
      }
      next
    }
    !inon { next }
    {
      i = ind(line); body = trim(line)
      if (child < 0) child = i
      if (i < child) { unknown = 1; next }
      if (i == child) {
        intypes = 0; typesind = ""
        if (body ~ /^-/) { x = body; sub(/^-[ \t]*/, "", x); if (x ~ /^[[{*&]/) unknown = 1; else add(x); cur = ""; next }
        k = keyof(body)
        if (k == "<<") { unknown = 1; cur = ""; next }
        add(k); cur = k
        childval(k, valof(body))
        next
      }
      if ((cur != "pull_request" && cur != "pull_request_target") || unread[cur]) next
      if (intypes) {
        if (body ~ /^-/ && i >= typesind) {
          x = body; sub(/^-[ \t]*/, "", x)
          if (x ~ /^[*&[{|>]/) unread[cur] = 1; else types[cur] = types[cur] " " unq(x)
          next
        }
        if (i <= typesind) intypes = 0
        else next
      }
      if (typesind == "" && keyof(body) == "types") { typesind = i; typesval(cur, valof(body)); next }
    }
    END {
      cover = "no"; bounded = "no"
      if ("pull_request" in trig) cover = "yes"
      if (("pull_request_target" in trig) && prtruns("pull_request_target")) cover = "yes"
      for (k in trig) if (k == "pull_request" || k == "pull_request_target") {
        r = readies(k)
        if (r == "yes") bounded = "yes"
        else if (r == "unknown" && bounded != "yes") bounded = "unknown"
      }
      if (unknown) cover = "unknown"
      gsub(/\037/, " ", name)
      printf "%s\037%s\037%s\037%s\n", category, cover, name, bounded
    }'
}

# _ready_ci_files — payload on stdin → a JSON array of the default branch's
# workflow files, {path, category, cover, name, bounded}; `[]` when the
# default branch has no .github/workflows (GraphQL answers null for a path
# that does not exist: no PR CI), `null` when the tree was not read. A file
# whose text was not read has cover "unknown".
_ready_ci_files() {
  local listing path text facts out="" category cover name bounded
  listing="$(jq -r '.data.repository | if has("workflows") and .workflows == null then "none"
      else .workflows.entries
      | if type != "array" then "null"
        else .[] | select((.path // "") | test("\\.ya?ml$"))
             | [.path, (if (.object.text | type) == "string" then (.object.text | @base64) else "-" end)] | @tsv end end')" ||
    return 1
  if [ "$listing" = null ]; then echo null; return 0; fi
  if [ "$listing" = none ]; then echo '[]'; return 0; fi
  while IFS=$'\t' read -r path text; do
    [ -n "$path" ] || continue
    if [ "$text" = - ]; then
      category="" cover=unknown name="" bounded=unknown
    else
      facts="$(printf '%s' "$text" | base64 -d | ready_ci_workflow_facts)" || return 1
      IFS=$'\037' read -r category cover name bounded <<<"$facts"
    fi
    out+="$(jq -cn --arg p "$path" --arg c "$category" --arg v "${cover:-unknown}" --arg n "$name" \
      --arg b "${bounded:-unknown}" '{path: $p, category: $c, cover: $v, name: $n, bounded: ($b != "no")}'),"
  done <<<"$listing"
  printf '[%s]\n' "${out%,}"
}

# jq definitions both readers share: dates, the head's arrival and the waiver.
# shellcheck disable=SC2016 # jq, not shell
READY_CI_JQ_DEFS='
  def epoch: try (sub("\\.[0-9]+Z$"; "Z") | fromdateiso8601) catch null;
  # The newest ready moment, else the opening.
  def ready_since($pr):
    (([$pr.timelineItems.nodes[]?.createdAt // empty] | max) // $pr.createdAt // null)
    | if . == null then null else epoch end;
  # When the head arrived, as near as GitHub says: the newest of the
  # opening, the head commit'"'"'s own date and a force-push to it. A push
  # leaves no dated event, so the commit date stands in (an author can
  # date it later, which only waits longer).
  def arrival($pr; $head):
    [ $pr.createdAt, ($pr.commits.nodes[0].commit.committedDate // empty),
      ($pr.pushes.nodes[]? | select((.afterCommit.oid // "") == $head) | .createdAt) ]
    | map(epoch) | map(select(. != null)) | max;
  # The waiver: when the label is on the pull request now and its newest
  # application was by a maintainer (a user, never an App), that
  # application'"'"'s time; otherwise null.
  def waiver_at($pr; $maintainers; $label):
    ($maintainers | ascii_downcase | split(" ") | map(select(. != ""))) as $m
    | ([$pr.labels.nodes[]?.name] | any(. == $label)) as $carried
    | ([$pr.waivers.nodes[]? | select((.label.name // "") == $label)] | sort_by(.createdAt) | last) as $last
    | ($last.actor.login // "" | ascii_downcase) as $who
    | if ($carried | not) or $last == null then null
      elif ($last.actor.__typename // "") != "User" then null
      elif ([$m[] | select(. == $who)] | length) == 0 then null
      else (($last.createdAt // "") | epoch) end;
  # A suite at the head: its grade (below), and the workflow file it ran (its run'"'"'s
  # file path, else the file its workflow'"'"'s resourcePath names).
  def suite_file:
    .workflowRun.file.path
    // (.workflowRun.workflow.resourcePath // "" | if . == "" then null
        else ".github/workflows/" + (split("/") | last) end);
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
  # ...applied strictly after $after.
  def waiver_applied($pr; $maintainers; $label; $after):
    waiver_at($pr; $maintainers; $label) as $at
    | $at != null and $after != null and $at > $after;
'

# ready_ci_grade HEAD [MODE] — MODE ready (the default) bounds Actions suites
# by the ready moment; push (the ci=push merge gate) counts every suite at the
# head, there ci:waived lifts notrun as well as missing, and notrun comes as
# notrun:NAMES, the workflow files and apps that did not run.
ready_ci_grade() { # $1 = the head graded; payload on stdin → moved|red|pending|notrun|missing|waived|green|none
  local payload files
  payload="$(cat)"
  files="$(_ready_ci_files <<<"$payload")" || return 1
  jq -r --arg head "$1" --arg mode "${2:-ready}" --argjson skew "${READY_CI_SKEW_SECONDS:-60}" --argjson files "$files" \
    --arg maintainers "${READY_CI_MAINTAINERS:-}" --arg wlabel "$READY_CI_WAIVER_LABEL" "$READY_CI_JQ_DEFS"'
    def rank: {"red": 4, "pending": 3, "notrun": 2, "green": 1}[.];
    def worse($a; $b): if ($a | rank) >= ($b | rank) then $a else $b end;
    def newest: if length == 0 then null else max_by([.ep, (.grade | rank)]) end;
    def status_grade:
      (.state // "") as $st
      | if $st == "PENDING" or $st == "EXPECTED" then "pending"
        elif $st == "SUCCESS" then "green"
        else "red" end;
    def pr_event: . == "pull_request" or . == "pull_request_target";
    # One workflow file at the head: its newest pull-request suite is its
    # word, and a non-PR suite (a push) speaks too only when it is at least
    # as new, the worse of the two winning. So a green PR rerun clears an
    # older red push suite, and a newer push suite never clears a PR red.
    def file_grade:
      (map(select(.event | pr_event)) | newest) as $p
      | (map(select(.event | pr_event | not)) | newest) as $o
      | if $p == null then $o.grade
        elif $o == null then $p.grade
        elif $o.ep >= $p.ep then worse($o.grade; $p.grade)
        else $p.grade end;
    .data.repository as $repo
    | ($repo.pullRequest // {}) as $pr
    | ($pr.commits.nodes[0].commit // {}) as $c
    | if ($pr.headRefOid // "") != $head then "moved"
      elif ($c.oid // "") != $head then "pending"
      else
        # Unknown coverage holds only for a file that could be covered: an
        # unparseable housekeeping, release, build or deploy file never is.
        ($files | if . == null then false else any(.cover == "unknown"
           and ((.category as $k | ["housekeeping", "release", "build", "deploy"] | index($k)) == null)) end) as $unknown
        | ($files // [] | map(select(.category == "housekeeping") | .path)) as $housekeeping
        # Covered: must report. Release, build, deploy and housekeeping never are.
        | (if $files == null then null else
             $files | map(select(.cover == "yes"
               and ((.category as $k | ["housekeeping", "release", "build", "deploy"] | index($k)) == null)) | .path)
           end) as $covered
        | ($mode == "push") as $push
        | ready_since($pr) as $since
        # A covered workflow that does not run on ready_for_review gets no run
        # after the ready moment: its suites at this head count whenever
        # they were created, as crew counts them.
        | ($files // [] | map(select(.cover == "yes" and (.bounded | not)) | .path)) as $unbounded
        | ($c.checkSuites // {}) as $cs
        | [ $cs.nodes[]?
            | suite_file as $file
            | ((.app.slug // "") == "github-actions") as $actions
            | select($file != null or (.checkRuns.totalCount // 0) > 0)
            | select($file == null or ($housekeeping | index($file)) == null)
            | ((.createdAt // "" | epoch) // 0) as $ep
            # The ready-moment bound applies to Actions suites only, and
            # never under ci=push.
            | select($push or ($actions | not) or ($file != null and ($unbounded | index($file)) != null)
                     or ($since != null and $ep >= $since - $skew))
            | {file: $file, app: (.app.slug // "?"), event: (.workflowRun.event // ""), ep: $ep, grade: suite_grade,
               cancelled: ((.conclusion // "") == "CANCELLED")}
            | .family = (if .event | pr_event then "pull_request" else .event end) ] as $suites
        # A cancelled suite is superseded by a suite of the same file and the
        # same event family (pull_request and pull_request_target are one
        # family; any other event is its own) that was not cancelled and is
        # as new or newer: the cancel a concurrency group makes when the
        # ready run starts, or a run cancelled under a newer run of the file.
        # Otherwise it stays red.
        | ($suites | map(select(.file != null)) | group_by(.file)
           | map(. as $all
                 | [$all[] | . as $s
                    | select(($s.cancelled | not)
                             or ([$all[] | select((.cancelled | not) and .family == $s.family and .ep >= $s.ep)] | length) == 0)]
                 | {file: .[0].file, grade: file_grade})) as $byfile
        | ($byfile | map(select(.file as $f | ($covered // []) | index($f) != null))) as $coveredfiles
        | ($byfile | map(select(.file as $f | ($covered // []) | index($f) == null))) as $otherfiles
        # Another app: its newest suite at the head is its word.
        | ($suites | map(select(.file == null)) | group_by(.app) | map(newest | {app, grade})) as $apps
        | ([($c.status // {}).contexts[]? | status_grade]) as $statuses
        # Every word but a missing workflow: covered files, apps, statuses,
        # and red or pending from a workflow that is not covered.
        | (($coveredfiles | map(.grade)) + ($apps | map(.grade)) + $statuses
           + ($otherfiles | map(.grade) | map(select(. == "red" or . == "pending")))) as $g
        | [($covered // [])[] | . as $p | select(($coveredfiles | map(.file) | index($p)) == null)] as $missing
        | (($cs.totalCount // 0) > ($cs.nodes // [] | length)) as $truncated
        # A waiver counts only after the head arrived and was marked ready
        # (under ci=ready), and after the first suite at this head.
        | ([(if $push then null else ready_since($pr) end), arrival($pr; $head),
            ([$cs.nodes[]? | .createdAt // empty | epoch] | map(select(. != null)) | min)]
           | map(select(. != null)) | max) as $after
        | if ($g | index("red")) != null then "red"
          elif $covered == null or $unknown or ($since == null and ($push | not)) then "pending"
          elif ($g | index("pending")) != null then "pending"
          elif ($g | index("notrun")) != null then
            if $push and ($missing | length) == 0 and waiver_applied($pr; $maintainers; $wlabel; $after)
            then "waived"
            # Under ci=push the word names what did not run: notrun:A, B.
            elif $push then "notrun:" + ([($coveredfiles[] | select(.grade == "notrun") | .file),
                                          ($apps[] | select(.grade == "notrun") | .app)] | join(", "))
            else "notrun" end
          elif ($missing | length) > 0 then
            if $truncated then "pending"
            elif ($coveredfiles | any(.grade == "green"))
                 and waiver_applied($pr; $maintainers; $wlabel; $after) then "waived"
            else "missing" end
          elif ($g | index("green")) != null then "green"
          else "none" end
      end' <<<"$payload"
}

# ready_ci_unbounded — payload on stdin → the covered workflow files whose
# pull-request trigger does not name ready_for_review, one per line. The
# guide asks for it on every covered workflow; the sweep warns once.
ready_ci_unbounded() {
  local files
  files="$(_ready_ci_files)" || return 0
  jq -r '.[]? | select(.cover == "yes" and (.bounded | not)
      and ((.category as $k | ["housekeeping", "release", "build", "deploy"] | index($k)) == null)) | .path' <<<"$files"
}

# ready_ci_since — payload on stdin → epoch of the newest ready moment, else
# of the pull request's opening; nothing when neither reads.
ready_ci_since() {
  jq -r "$READY_CI_JQ_DEFS"'.data.repository.pullRequest as $pr | ready_since($pr) // empty' 2>/dev/null || true
}

# ready_ci_push_facts HEAD — payload on stdin → one JSON line for the merge
# gate under ci=push:
#   covered       how many covered pull-request workflows the default branch
#                 has (then no checks at all is never no CI); null when its
#                 workflows were not read (only no .github/workflows at all
#                 is 0)
#   wait_from     the newest of the head's arrival and the pull request's
#                 updatedAt: the no-checks grace runs from it (updatedAt only
#                 ever lengthens the wait)
#   arrival       the head's arrival
#   waiver_at     when a maintainer's ci:waived now on it was applied, or null
#   housekeeping  the default branch's housekeeping workflows as the rollup
#                 names them: their `name:`, or their path when unnamed
ready_ci_push_facts() {
  local payload files
  payload="$(cat)"
  files="$(_ready_ci_files <<<"$payload")" || return 1
  jq -c --arg head "$1" --argjson files "$files" --arg maintainers "${READY_CI_MAINTAINERS:-}" \
    --arg wlabel "$READY_CI_WAIVER_LABEL" "$READY_CI_JQ_DEFS"'
    (.data.repository.pullRequest // {}) as $pr
    | arrival($pr; $head) as $arrival
    | ($files // [] | map(select(.cover != "no"
         and ((.category as $k | ["housekeeping", "release", "build", "deploy"] | index($k)) == null)))) as $cov
    | {covered: (if $files == null then null else ($cov | length) end),
       arrival: $arrival,
       wait_from: ([$arrival, (($pr.updatedAt // "") | epoch)] | map(select(. != null)) | max),
       waiver_at: waiver_at($pr; $maintainers; $wlabel),
       housekeeping: ($files // [] | map(select(.category == "housekeeping")
         | if .name != "" then .name else .path end))}' <<<"$payload"
}

# ready_ci_waivers CONF → the maintainer= logins, one line; empty when there
# is no line. A doubled line or a malformed login is an error (rc 2): the
# sweep and the gate read the same line, and neither guesses.
ready_ci_waivers() {
  local line value="" seen=false login
  local -a row=()
  [ -f "$1" ] || { echo "settings: missing config: $1" >&2; return 2; }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      maintainer=*)
        [ "$seen" = false ] || { echo "settings: duplicate maintainer= line in $1" >&2; return 2; }
        seen=true value="${line#maintainer=}" ;;
    esac
  done <"$1"
  read -r -a row <<<"$value"
  for login in ${row[@]+"${row[@]}"}; do
    case "$login" in
      *[!A-Za-z0-9-]*) echo "settings: malformed maintainer login '$login' in $1" >&2; return 2 ;;
    esac
  done
  printf '%s\n' "${row[*]-}"
}

# ready_ci_word HEAD NOW — payload on stdin → green|red|pending|notrun|missing|
# missing-late|waived|noci|moved. none becomes pending inside the grace and
# noci after it; missing becomes missing-late after it (still a hold: the
# caller warns). A ready moment that cannot be read never starts the grace's
# clock, so it holds. An unreadable or unparseable payload is pending.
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
ready_ci_mergeable() { [ "$1" = green ] || [ "$1" = noci ] || [ "$1" = waived ]; }
