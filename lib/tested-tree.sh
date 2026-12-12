#!/usr/bin/env bash
# lib/tested-tree.sh — no duplicate test CI after a merge (#645). Pure: no git,
# no gh, no network. actions/tested-tree gathers the facts.
#
# A pull_request run tests refs/pull/N/merge: the pull request's head merged
# into its base as the base stood when the run started. Its tree is the exact
# content that passed. When a merge lands on the default branch, the new
# commit's tree is compared with that one; equal trees are the same content,
# whatever the commit (a merge commit, a squash or a rebase each mint a new
# SHA over the same tree), so the push's test CI would re-test what already
# passed and is skipped. A base that moved after the pull request's run gives
# a different tree, and CI runs, which is correct.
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
# Its record of the tree is self-reported by that run (docs/CONSUMERS.md).

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
else
  set -u
fi

# tested_tree_decide — facts in the environment:
#   EVENT        the event this run answers (push is the only one that skips)
#   CATEGORY     this workflow file's first line
#   PUSH_TREE    the pushed commit's tree; empty when unread
#   MERGED_HEAD  the head SHA of the pull request whose merge is the pushed
#                commit; empty when none, or unread
#   OWN_PATH     this workflow's path, .github/workflows/<file>
#   HEAD_CHECKOUT  yes when the workflow checks out the pull request's head
#                rather than its merge ref; its record proves nothing about a merge
#   CANDIDATES   one line per tested-tree artifact the API returned:
#                "<artifact name> <run head sha> <run event> <run conclusion> <run path> <expired>"
# Output: `duplicate=true` or `duplicate=false`, then a `reason:` line.
tested_tree_decide() {
  local name head event conclusion path expired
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
  if [ "${HEAD_CHECKOUT:-}" = yes ]; then
    printf 'duplicate=false\nreason: this workflow checks out the pull request head, not the merge ref it would record\n'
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
  while read -r name head event conclusion path expired; do
    [ -n "${head:-}" ] || continue
    # The tree is compared here, not left to the API's name filter.
    [ "$name" = "ceremony-tested-tree-$PUSH_TREE" ] || continue
    [ "$head" = "$MERGED_HEAD" ] || continue
    [ "$event" = pull_request ] || continue
    [ "$conclusion" = success ] || continue
    [ "$path" = "$OWN_PATH" ] || continue
    [ "$expired" = false ] || continue
    printf 'duplicate=true\nreason: the merged pull request passed this workflow on tree %s\n' "$PUSH_TREE"
    return 0
  done <<<"${CANDIDATES:-}"
  printf 'duplicate=false\nreason: no successful run of this workflow on the merged pull request tested tree %s\n' "$PUSH_TREE"
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  tested_tree_decide
fi
