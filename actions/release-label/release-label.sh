#!/usr/bin/env bash
set -euo pipefail

# release-label.sh --repo <owner/repo> --pr <n> [--format text|json]
#
# The release guard (#652): a pull request that turns a version into a
# release must carry the `release` label. One command, two drivers — crew's
# engine runs it and posts the result as an App check run named
# `release-label` (driver=crew), and the housekeeping caller's release-label
# job runs it through actions/release-label (driver=actions). Branch
# protection requires the check either way.
#
# Token in, nothing else: it reads the pull request, its merge base and each
# version file through the API with GH_TOKEN, and .github/labels.conf from
# the checked-out default branch (LABELS_CONF overrides the path). It never
# checks out the pull request's head, so a privileged token never meets PR
# code.
#
# The version files are labels.conf's version_file= (VERSION when absent),
# read at the MERGE BASE and at the head: the merge base, not the base
# branch's tip, because a branch that never touched VERSION does not change
# it on merge however far main has moved since.
#
# Exit codes: 0 the check passes, 1 it fails, 2 no verdict (a usage error or
# an unreadable fact). On 0 and 1, --format json prints the check run's body
# exactly as POST /repos/{owner}/{repo}/check-runs takes it, so the poster
# adds nothing; on 2 it prints nothing to stdout, and the poster posts
# nothing. A guard that cannot read its facts never invents a verdict
# (lib/read.sh's rule), and a missing required check blocks the merge just
# as a red one does.

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/release-guard.sh
. "$HERE/../../lib/release-guard.sh"
# shellcheck source=lib/read.sh
. "$HERE/../../lib/read.sh"

CHECK_NAME=release-label

nope() { # no verdict
  printf 'release-label: %s\n' "$*" >&2
  exit 2
}

repo="" pr="" format=text
while [ $# -gt 0 ]; do
  case "$1" in
    --repo) repo="${2-}"; shift 2 || nope "--repo needs a value" ;;
    --pr) pr="${2-}"; shift 2 || nope "--pr needs a value" ;;
    --format) format="${2-}"; shift 2 || nope "--format needs a value" ;;
    -h | --help) sed -n '4,4p' "${BASH_SOURCE[0]}" | sed 's/^# //'; exit 0 ;;
    *) nope "unknown argument: $1" ;;
  esac
done
case "$repo" in
  [A-Za-z0-9]*/[A-Za-z0-9._-]*) ;;
  *) nope "--repo must be <owner>/<repo> (got '$repo')" ;;
esac
case "$pr" in
  "" | *[!0-9]*) nope "--pr must be a pull request number (got '$pr')" ;;
esac
case "$format" in
  text | json) ;;
  *) nope "--format must be text or json (got '$format')" ;;
esac

conf="${LABELS_CONF:-.github/labels.conf}"
mapfile -t version_files < <(conf_version_files "$conf" || echo "__invalid__")
for f in "${version_files[@]}"; do
  [ "$f" != "__invalid__" ] || nope "cannot read version_file= from $conf"
done

pull=""
guarded_read pull gh api "repos/$repo/pulls/$pr" ||
  nope "cannot read pull request #$pr: $(read_failure_reason "$READ_FAILURE_STDERR")"
head_sha="$(jq -er '.head.sha' <<<"$pull")" || nope "pull request #$pr carries no head sha"
base_sha="$(jq -er '.base.sha' <<<"$pull")" || nope "pull request #$pr carries no base sha"
labelled=no
if jq -e '[.labels[]?.name] | index("release")' <<<"$pull" >/dev/null; then labelled=yes; fi

compare=""
guarded_read compare gh api "repos/$repo/compare/$base_sha...$head_sha" ||
  nope "cannot read the merge base of #$pr: $(read_failure_reason "$READ_FAILURE_STDERR")"
merge_base="$(jq -er '.merge_base_commit.sha' <<<"$compare")" ||
  nope "the compare of #$pr carries no merge base"

version_at() { # $1 = path, $2 = sha → the version, empty when the file is absent
  local path="$1" sha="$2" raw
  if ! guarded_read raw gh api -H "Accept: application/vnd.github.raw+json" "repos/$repo/contents/$path?ref=$sha"; then
    # Absent is a fact (a new or deleted file); every other failure is not.
    case "$READ_FAILURE_STDERR" in
      *"HTTP 404"*) return 0 ;;
    esac
    nope "cannot read $path at $sha: $(read_failure_reason "$READ_FAILURE_STDERR")"
  fi
  case "$raw" in
    # The decision's separator; no real version carries one.
    *"|"*) nope "$path at $sha holds a '|', which no version carries" ;;
  esac
  case "$path" in
    package.json | */package.json)
      # The version field through a JSON parser, never a regex (lib/version.sh).
      jq -er 'if (.version | type) == "string" and .version != "" then .version else error("no version field") end' <<<"$raw" ||
        nope "$path at $sha has no version field"
      ;;
    *) tr -d '[:space:]' <<<"$raw"; echo ;;
  esac
}

pairs=""
present=false
for f in "${version_files[@]}"; do
  base_ver="$(version_at "$f" "$merge_base")" || exit 2
  head_ver="$(version_at "$f" "$head_sha")" || exit 2
  if [ -n "$base_ver" ] || [ -n "$head_ver" ]; then present=true; fi
  pairs+="$f|$base_ver|$head_ver"$'\n'
done
# Not one version file on either side is a conf error, not a pass: a
# package.json repository without version_file= would otherwise stay green
# on every release forever.
[ "$present" = true ] ||
  nope "none of the version files (${version_files[*]}) exists at the merge base or the head of #$pr — name the right one with version_file= in $conf"

IFS=$'\t' read -r conclusion title summary < <(release_guard_decide "$labelled" <<<"$pairs")

if [ "$format" = json ]; then
  jq -n --arg name "$CHECK_NAME" --arg sha "$head_sha" --arg c "$conclusion" \
    --arg t "$title" --arg s "$summary" \
    '{name: $name, head_sha: $sha, status: "completed", conclusion: $c, output: {title: $t, summary: $s}}'
else
  printf 'release-label: %s: %s — %s\n' "$conclusion" "$title" "$summary"
fi
[ "$conclusion" = success ]
