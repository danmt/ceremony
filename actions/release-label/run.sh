#!/usr/bin/env bash
set -euo pipefail

# The composite action's executable boundary (#652). The command takes the
# default branch's labels.conf as a file, the way crew's engine hands it a
# checkout; here no checkout exists — the job checks out nothing, so the
# privileged pull_request_target token never meets PR code — and the conf
# is read from the base branch through the API instead. A failed read is
# no verdict, and the job goes red rather than green.

[ -n "${PR_NUMBER:-}" ] || {
  echo "release-label: pull request number is unavailable" >&2
  exit 2
}
[ -n "${BASE_REF:-}" ] || {
  echo "release-label: the pull request's base branch is unavailable" >&2
  exit 2
}
conf="$(mktemp)"
trap 'rm -f "$conf"' EXIT
gh api -H "Accept: application/vnd.github.raw+json" \
  "repos/$GITHUB_REPOSITORY/contents/.github/labels.conf?ref=$BASE_REF" >"$conf" || {
  echo "release-label: cannot read .github/labels.conf on $BASE_REF" >&2
  exit 2
}
LABELS_CONF="$conf" bash "$GITHUB_ACTION_PATH/release-label.sh" \
  --repo "$GITHUB_REPOSITORY" --pr "$PR_NUMBER"
