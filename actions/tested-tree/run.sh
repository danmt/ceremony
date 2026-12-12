#!/usr/bin/env bash
set -euo pipefail

# The composite action's executable boundary (#645). It gathers the facts
# lib/tested-tree.sh decides on. Everything is read through the API; nothing
# is checked out. On a pull_request run it names the tree to record; on a push
# it writes `duplicate` to the step's outputs. A read that fails is a fact
# that could not be established, and every such fact answers
# duplicate=false: CI runs.

# shellcheck source=lib/tested-tree.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/../../lib/tested-tree.sh"

: "${GITHUB_REPOSITORY:?}" "${GITHUB_EVENT_NAME:?}" "${GITHUB_SHA:?}" "${GITHUB_OUTPUT:?}"
repo="$GITHUB_REPOSITORY"
say() { printf 'tested-tree: %s\n' "$*"; }

tree_of() { # $1 = commit → its tree SHA, or nothing
  gh api "repos/$repo/git/commits/$1" --jq '.tree.sha' 2>/dev/null || true
}

case "$GITHUB_EVENT_NAME" in
  pull_request)
    # GITHUB_SHA is refs/pull/N/merge's commit: the content this run tests.
    tree="$(tree_of "$GITHUB_SHA")"
    if ! [[ "$tree" =~ ^[0-9a-f]{40}([0-9a-f]{24})?$ ]]; then
      say "the merge ref's tree is unread — nothing recorded, so a merge of this head re-runs CI"
      echo "duplicate=false" >>"$GITHUB_OUTPUT"
      exit 0
    fi
    file="${RUNNER_TEMP:-/tmp}/ceremony-tested-tree.txt"
    printf 'tree %s\nmerge %s\n' "$tree" "$GITHUB_SHA" >"$file"
    {
      echo "record=$tree"
      echo "record-file=$file"
      echo "duplicate=false"
    } >>"$GITHUB_OUTPUT"
    say "recording tree $tree (merge ref $GITHUB_SHA); the run's own conclusion says whether it passed"
    exit 0
    ;;
  push) ;;
  *)
    echo "duplicate=false" >>"$GITHUB_OUTPUT"
    say "a $GITHUB_EVENT_NAME run is never a post-merge duplicate"
    exit 0
    ;;
esac

# GITHUB_WORKFLOW_REF is owner/repo/.github/workflows/<file>@<ref>.
OWN_PATH="${GITHUB_WORKFLOW_REF:-}"
OWN_PATH="${OWN_PATH#"$repo"/}"
OWN_PATH="${OWN_PATH%%@*}"
case "$OWN_PATH" in .github/workflows/*) ;; *) OWN_PATH="" ;; esac

CATEGORY=""
HEAD_CHECKOUT=""
if [ -n "$OWN_PATH" ] && workflow="$(gh api -H "Accept: application/vnd.github.raw+json" \
  "repos/$repo/contents/$OWN_PATH?ref=$GITHUB_SHA" 2>/dev/null)"; then
  CATEGORY="$(printf '%s\n' "$workflow" | head -n 1 | tr -d '\r')"
  # A workflow that checks out the pull request's head instead of its merge
  # ref tested a tree the merge never produces, so its record proves nothing
  # about the merge: it never skips.
  if grep -qE 'pull_request\.head\.(sha|ref)' <<<"$workflow"; then HEAD_CHECKOUT=yes; fi
fi

PUSH_TREE="$(tree_of "$GITHUB_SHA")"
# The filter is passed through the environment, never spliced into the program.
MERGED_HEAD="$(PUSHED="$GITHUB_SHA" gh api "repos/$repo/commits/$GITHUB_SHA/pulls" \
  --jq '[.[] | select(.merged_at != null and .merge_commit_sha == env.PUSHED) | .head.sha] | first // empty' \
  2>/dev/null || true)"

# One line per artifact the name filter returns, carrying the artifact's own
# name: the decision compares it with the pushed tree itself rather than
# trusting the API's filter alone.
CANDIDATES=""
if [ -n "$PUSH_TREE" ] && [ -n "$MERGED_HEAD" ]; then
  while read -r art_name run_id run_head expired; do
    [ -n "${run_id:-}" ] || continue
    [ "$run_head" = "$MERGED_HEAD" ] || continue
    if run="$(gh api "repos/$repo/actions/runs/$run_id" \
      --jq '"\(.event) \(.conclusion) \(.path)"' 2>/dev/null)"; then
      CANDIDATES+="$art_name $run_head $run $expired"$'\n'
    fi
  done < <(gh api -X GET "repos/$repo/actions/artifacts" \
    -f name="ceremony-tested-tree-$PUSH_TREE" -f per_page=100 \
    --jq '.artifacts[] | "\(.name) \(.workflow_run.id) \(.workflow_run.head_sha) \(.expired)"' 2>/dev/null || true)
fi

export EVENT=push CATEGORY HEAD_CHECKOUT PUSH_TREE MERGED_HEAD OWN_PATH CANDIDATES
answer="$(tested_tree_decide)"
printf '%s\n' "$answer" | sed -n 's/^reason: /tested-tree: /p'
printf '%s\n' "$answer" | grep -E '^duplicate=(true|false)$' >>"$GITHUB_OUTPUT"
