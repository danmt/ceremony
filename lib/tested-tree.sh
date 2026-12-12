#!/usr/bin/env bash
# lib/tested-tree.sh — no duplicate test CI after a merge (#645). Pure: no git,
# no gh, no network. actions/tested-tree gathers the facts.
#
# A pull_request run tests refs/pull/N/merge: the pull request's head merged
# into its base as the base stood when the run started. When a merge lands on
# the default branch, the new commit's tree is compared with the tree each of
# the merged pull request's jobs RECORDED having tested; equal trees are the
# same content, whatever the commit (a merge commit, a squash or a rebase each
# mint a new SHA over the same tree), so the push's test CI would re-test what
# already passed and is skipped. A base that moved after the pull request's
# run gives a different tree, and CI runs.
#
# Nothing skips unless it asked to and proved it. A workflow opts in with a
# `# tested-tree: merge-ref` line, and every job tied to the answer records,
# after its checkout, the tree it actually checked out (`git rev-parse
# HEAD^{tree}`), and only when that is the merge ref's tree: a job that
# checked out the pull request's head records nothing, so it never skips. A
# tied job whose steps can differ between the pull request and the push (an
# event, a ref or a secret in it, or a reusable workflow) refuses the skip
# for the whole workflow. Under-skipping is the safe side.
#
# Every doubt runs CI. A fact that could not be read, a push no pull request
# explains, a workflow that is not a test or guard workflow, a run that did
# not succeed or an artifact past its retention: each answers duplicate=false.
# Release, build and deploy are never skipped: the answer is false for any
# workflow whose first line is not `# category: test` or `# category: guard`.
#
# The run that counts is the merged pull request's own successful run of
# this same workflow, the run the merge gate (the sweep, or crew's engine;
# no branch protection is assumed) already accepted as the merge's proof.
# Its records are written by that run's own jobs (docs/CONSUMERS.md).

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
else
  set -u
fi

# tested_tree_scan — a workflow file on stdin → its opt-in and its tied jobs:
#   opt-in                  the file carries `# tested-tree: merge-ref`
#   tied <job>              a job whose text reads needs.tested-tree.outputs.duplicate
#   taint <job> <why>       a tied job that may run differently on a push
tested_tree_scan() {
  awk '
    function flush() {
      if (job == "" || !tied) return
      print "tied " job
      if (why != "") print "taint " job " " why
    }
    { line = $0; sub(/\r$/, "", line) }
    line ~ /^#[ \t]*tested-tree:[ \t]*merge-ref[ \t]*$/ { print "opt-in" }
    line ~ /^jobs:[ \t]*$/ { on = 1; next }
    on && line ~ /^[^ \t#]/ { flush(); on = 0; job = ""; next }
    on && line ~ /^  [A-Za-z0-9_-]+:[ \t]*$/ {
      flush(); job = line; sub(/^  /, "", job); sub(/:.*$/, "", job); tied = 0; why = ""; next }
    on && job != "" {
      code = line; sub(/^[ \t]*#.*$/, "", code)
      if (code ~ /needs\.tested-tree\.outputs\.duplicate/) tied = 1
      if (why == "") {
        if (code ~ /github\.event_name/) why = "reads github.event_name"
        else if (code ~ /github\.(ref|ref_name|ref_type|base_ref|head_ref)([^A-Za-z_]|$)/) why = "reads a git ref of the event"
        else if (code ~ /secrets\./) why = "reads a secret"
        else if (code ~ /env\.[A-Za-z0-9_]*SECRET/) why = "reads a secret through env"
        else if (code ~ /github\.event\./ && code !~ /github\.event\.pull_request\.draft/) why = "reads the event payload"
        else if (code ~ /^    uses:/) why = "calls a reusable workflow"
      }
    }
    END { flush() }'
}

# tested_tree_decide — facts in the environment:
#   EVENT        the event this run answers (push is the only one that skips)
#   CATEGORY     this workflow file's first line
#   SCAN         tested_tree_scan's output for this workflow file
#   PUSH_TREE    the pushed commit's tree; empty when unread
#   MERGED_HEAD  the head SHA of the pull request whose merge is the pushed
#                commit; empty when none, or unread
#   OWN_PATH     this workflow's path, .github/workflows/<file>
#   CANDIDATES   one line per tested-tree artifact the API returned:
#                "<name> <run id> <run head> <run event> <run conclusion> <run path> <expired>"
# Output: `duplicate=true` or `duplicate=false`, then a `reason:` line.
tested_tree_decide() {
  local name run head event conclusion path expired job tied="" taint runs common r
  if [ "${EVENT:-}" != push ]; then
    printf 'duplicate=false\nreason: a %s run is never a post-merge duplicate\n' "${EVENT:-unknown}"
    return 0
  fi
  case "${CATEGORY:-}" in
    "# category: test" | "# category: guard") ;;
    *)
      printf 'duplicate=false\nreason: only test and guard workflows skip; this one reads %s\n' "'${CATEGORY:-}'"
      return 0
      ;;
  esac
  if ! grep -qx 'opt-in' <<<"${SCAN:-}"; then
    printf 'duplicate=false\nreason: this workflow has not opted in (no "# tested-tree: merge-ref" line)\n'
    return 0
  fi
  tied="$(sed -n 's/^tied //p' <<<"${SCAN:-}")"
  if [ -z "$tied" ]; then
    printf 'duplicate=false\nreason: no job is tied to the answer\n'
    return 0
  fi
  taint="$(sed -n 's/^taint //p' <<<"${SCAN:-}")"
  taint="${taint%%$'\n'*}"
  if [ -n "$taint" ]; then
    printf 'duplicate=false\nreason: a tied job may run differently on a push: %s\n' "$taint"
    return 0
  fi
  if [ -z "${PUSH_TREE:-}" ] || [ -z "${OWN_PATH:-}" ]; then
    printf 'duplicate=false\nreason: the pushed tree or this workflow path is unread\n'
    return 0
  fi
  if [ -z "${MERGED_HEAD:-}" ]; then
    printf 'duplicate=false\nreason: no merged pull request explains this push\n'
    return 0
  fi
  # One run of the merged pull request must have recorded the pushed tree
  # for EVERY tied job; the runs that did, per job, are intersected.
  common=""
  for job in $tied; do
    runs=""
    while read -r name run head event conclusion path expired; do
      [ -n "${expired:-}" ] || continue
      # The tree and the job are compared here, not left to the API's filter.
      [ "$name" = "ceremony-tested-tree-$PUSH_TREE-$job" ] || continue
      [ "$head" = "$MERGED_HEAD" ] || continue
      [ "$event" = pull_request ] || continue
      [ "$conclusion" = success ] || continue
      [ "$path" = "$OWN_PATH" ] || continue
      [ "$expired" = false ] || continue
      runs+="$run"$'\n'
    done <<<"${CANDIDATES:-}"
    if [ "$job" = "$(head -n 1 <<<"$tied")" ]; then
      common="$runs"
    else
      common="$(grep -Fxf <(printf '%s' "$runs") <<<"$common" || true)"
    fi
    if [ -z "$(tr -d '\n' <<<"$common")" ]; then
      printf 'duplicate=false\nreason: no successful run of the merged pull request recorded tree %s for every tied job (first missing: %s)\n' "$PUSH_TREE" "$job"
      return 0
    fi
  done
  r="$(head -n 1 <<<"$common")"
  printf 'duplicate=true\nreason: the merged pull request'\''s run %s tested tree %s in every tied job\n' "$r" "$PUSH_TREE"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  tested_tree_decide
fi
