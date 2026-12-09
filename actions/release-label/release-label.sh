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
# The version files are labels.conf's version_file= (VERSION when absent).
# The comparison reads each at the MERGE BASE and at the head: the merge
# base, not the base branch's tip, because a branch that never touched
# VERSION does not change it on merge however far main has moved since. Each
# is also read at the base branch's tip, the tree labels.conf came from, for
# one question only — does the file exist? A file on neither the tip nor the
# head is a typo; one on the tip but at neither end of the PR is a track the
# PR does not reach, and releases nothing.
#
# Exit codes: 0 the check passes, 1 it fails, 2 no verdict for now (a usage
# error or a transient unreadable fact). On 0 and 1, --format json prints the
# check run's body exactly as POST /repos/{owner}/{repo}/check-runs takes it,
# so the poster adds nothing (its external_id, `release=yes|no`, is the label
# state the verdict was judged on, read with head_sha); on 2 it prints nothing to stdout, the poster
# posts nothing, and the next pass tries again. A guard that cannot read its
# facts never invents a verdict (lib/read.sh's rule), and a missing required
# check blocks the merge just as a red one does.
#
# A fault in the repository's configuration is exit 1, not 2: a missing
# labels.conf, a malformed version_file=, a listed file missing from both the
# base branch's tip and the PR's head, a path naming a directory or a
# symlink, a package.json with no version field, a version holding a
# separator. A retry never fixes one, so the check goes red with the title
# "no verdict: configuration error" and the fault in its summary — visible
# on the PR, and never a pass.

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

pull=""
guarded_read pull gh api "repos/$repo/pulls/$pr" ||
  nope "cannot read pull request #$pr: $(read_failure_reason "$READ_FAILURE_STDERR")"
head_sha="$(jq -er '.head.sha' <<<"$pull")" || nope "pull request #$pr carries no head sha"
base_sha="$(jq -er '.base.sha' <<<"$pull")" || nope "pull request #$pr carries no base sha"
labelled=no
if jq -e '[.labels[]?.name] | index("release")' <<<"$pull" >/dev/null; then labelled=yes; fi

report() { # $1 = conclusion, $2 = title, $3 = summary → the verdict, and the exit
  if [ "$format" = json ]; then
    # external_id (a field check-runs takes as-is) records the `release`
    # state this verdict was judged on, from the same read as head_sha: a
    # driver that merges on the verdict compares against it, so a label
    # moved after this read is never merged on a verdict about the other
    # state (#652).
    jq -n --arg name "$CHECK_NAME" --arg sha "$head_sha" --arg c "$1" \
      --arg t "$2" --arg s "$3" --arg rel "release=$labelled" \
      '{name: $name, head_sha: $sha, external_id: $rel, status: "completed", conclusion: $c, output: {title: $t, summary: $s}}'
  else
    printf 'release-label: %s: %s — %s\n' "$1" "$2" "$3"
  fi
  [ "$1" = success ] && exit 0
  exit 1
}

config_error() { # a fault in this repository's configuration: a red check that names it
  # Not exit 2. A retry never fixes a wrong conf, so a silent no-verdict
  # would leave the required check "Expected" forever with its reason in a
  # log nobody reads. It is still never a pass: the conclusion is failure,
  # and the title says no verdict was reached.
  printf 'release-label: no verdict: %s\n' "$1" >&2
  report failure "no verdict: configuration error" "$1"
}

[ -f "$conf" ] || config_error "$conf is missing; the guard reads version_file= from it"
version_files=()
conf_err="$(conf_version_files "$conf" 2>&1 >/dev/null)" ||
  config_error "${conf_err#settings: }"
mapfile -t version_files < <(conf_version_files "$conf")

compare=""
guarded_read compare gh api "repos/$repo/compare/$base_sha...$head_sha" ||
  nope "cannot read the merge base of #$pr: $(read_failure_reason "$READ_FAILURE_STDERR")"
merge_base="$(jq -er '.merge_base_commit.sha' <<<"$compare")" ||
  nope "the compare of #$pr carries no merge base"

VER=""
version_at() { # $1 = path, $2 = sha → VER, empty when the file is absent
  # Not a command substitution, so a transient read failure (nope, exit 2)
  # and a configuration fault (config_error, a red check) both end the
  # script from here.
  local path="$1" sha="$2" body kind
  VER=""
  if ! guarded_read body gh api "repos/$repo/contents/$path?ref=$sha"; then
    # Absent is a fact (a new or deleted file) only when GitHub says the
    # PATH is not found. Every other failure is not — a 404 that says
    # "No commit found for the ref" is a replica that has not seen a fresh
    # push yet, and reading it as a deleted file would pass an unlabelled
    # release.
    case "$READ_FAILURE_STDERR" in
      *"Not Found (HTTP 404)"*) return 0 ;;
    esac
    nope "cannot read $path at $sha: $(read_failure_reason "$READ_FAILURE_STDERR")"
  fi
  # The JSON form, not the raw one, so a path naming a directory (a listing),
  # a symlink or a submodule is refused instead of read as a version.
  kind="$(jq -r 'if type == "object" then (.type // "unknown") else "directory" end' <<<"$body" 2>/dev/null)" ||
    nope "cannot read $path at $sha: the contents API answered something other than JSON"
  case "$kind" in
    file) ;;
    dir | directory) config_error "$path at $sha is a directory, not a version file; fix version_file= in $conf" ;;
    *) config_error "$path at $sha is a $kind, not a version file; fix version_file= in $conf" ;;
  esac
  [ "$(jq -r '.encoding // ""' <<<"$body")" = base64 ] ||
    config_error "$path at $sha is too large for a version file"
  local raw
  raw="$(jq -r '.content' <<<"$body" | base64 -d 2>/dev/null)" ||
    nope "cannot decode $path at $sha"
  case "$path" in
    package.json | */package.json)
      # The version field through a JSON parser, never a regex (lib/version.sh).
      VER="$(jq -er 'if (.version | type) == "string" and .version != "" then .version else error("no version field") end' <<<"$raw")" ||
        config_error "$path at $sha has no version field"
      ;;
    *) VER="$(tr -d '[:space:]' <<<"$raw")" ;;
  esac
  # Checked on the version, never the file: a package.json carries `|` in
  # its scripts as a matter of course. `|` is the decision's separator, and
  # no version holds it or a line break.
  case "$VER" in
    *"|"* | *$'\n'* | *$'\t'* | *$'\r'*) config_error "the version in $path at $sha holds a '|', tab or line break, which no version carries" ;;
  esac
}

pairs=""
for f in "${version_files[@]}"; do
  # A typo is judged against the base branch's tip — the tree labels.conf
  # came from — not against the PR: a version file a later merge added to
  # main and to version_file= is absent from an older branch's merge base
  # and head alike, and that branch must not go red for it.
  version_at "$f" "$base_sha"
  tip_ver="$VER"
  version_at "$f" "$merge_base"
  base_ver="$VER"
  version_at "$f" "$head_sha"
  head_ver="$VER"
  # Missing from the tip is a typo unless this PR is the one adding it.
  [ -n "$tip_ver" ] || [ -n "$head_ver" ] ||
    config_error "$f exists neither on the base branch at $base_sha nor at the head of #$pr; name the right file with version_file= in $conf"
  # On the base branch but at neither end of this PR: a track the PR does
  # not reach, so it releases nothing.
  [ -n "$base_ver" ] || [ -n "$head_ver" ] || continue
  pairs+="$f|$base_ver|$head_ver"$'\n'
done

IFS=$'\t' read -r conclusion title summary < <(release_guard_decide "$labelled" <<<"$pairs")
report "$conclusion" "$title" "$summary"
