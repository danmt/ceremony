#!/usr/bin/env bash
# release-trigger.sh — one release merge, exactly one release run (#652).
#
# The trigger audit. A merge made with Actions' GITHUB_TOKEN raises no `push`,
# so the sweep's auto-merge dispatches the release caller by hand
# (release_workflow) and wakes push-triggered CI by hand (post_merge_workflow).
# A merge made with crew's App token raises `push` like a human's does, so in
# a driver=crew repository each hand dispatch would start its door a SECOND
# time — two release runs for one merge, the dangerous row of the audit.
#
# What makes "exactly one" hold is two facts about the repository's tree, and
# this script reads both:
#   1. each release track has exactly one caller of ceremony's release.yml
#      that a push to the default branch is guaranteed to start — zero and a
#      merge ships nothing, two and it ships twice. A push trigger counts only
#      when its branch filter admits the default branch; a `paths` filter can
#      skip the release merge, so it is a failure, not a guess; a caller no
#      push starts (a scratch exercise) starts no run.
#   2. under driver=crew nothing dispatches a release run by hand.
# The per-merge half — a push-raising merge dispatches nothing — is
# labels-reconcile's, pinned in test/labels-reconcile.test.sh.
#
# PARSED WITH yq (mikefarah v4, preinstalled on GitHub's Ubuntu runners), not
# by line shape: indentation, flow mappings and inline trigger lists all read
# the same. Whatever yq cannot attribute — a release.yml reference in the
# text that no job's `uses:` accounts for — fails rather than passes, because
# this guard's whole failure mode is silence.
#
# Usage: release-trigger.sh [workflows-dir] [labels-conf]
#   DEFAULT_BRANCH — the branch a release merge pushes to (the action passes
#   the repository's; without it, origin/HEAD, then a usage error).
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/driver.sh
. "$HERE/../../lib/driver.sh"

workflows_dir="${1:-${WORKFLOWS_DIR:-.github/workflows}}"
conf="${2:-${LABELS_CONF:-.github/labels.conf}}"

say() { printf 'release-trigger: %s\n' "$*"; }

# Herestrings, never `| grep -q`, throughout: grep -q exits at its first
# match, the writer takes EPIPE, and `pipefail` turns a match into a failure
# (#364) — a push trigger read as no trigger, at random.
yq_version="$(yq --version 2>/dev/null || true)"
if ! grep -q 'mikefarah' <<<"$yq_version"; then
  say "yq (mikefarah, v4) is required to read the workflows — it is preinstalled on GitHub's Ubuntu runners" >&2
  exit 2
fi

default_branch="${DEFAULT_BRANCH:-}"
if [ -z "$default_branch" ]; then
  default_branch="$(git symbolic-ref --short refs/remotes/origin/HEAD 2>/dev/null || true)"
  default_branch="${default_branch#origin/}"
fi
[ -n "$default_branch" ] || {
  say "set DEFAULT_BRANCH: the branch a release merge pushes to is unknown" >&2
  exit 2
}

driver=actions
if [ -f "$conf" ]; then
  driver="$(conf_driver "$conf")" || exit 2
fi

QUOTE_CLASS="[\"'\`]" # a JavaScript string's delimiters
# One `gh workflow run` flag before the name: -x or --long, its value joined
# by `=` or as the next word. A word is built from segments, so quotes, an
# Actions expression `${{ … }}` and a command substitution `$( … )` can sit
# inside one word (`-f notes="a b"`, `--ref ${{ github.ref_name }}`,
# `-f sha=$(git rev-parse HEAD)`). No segment may be a bare shell separator,
# so the match ends at the command. SEG is a segment that may open a word
# (no leading `-`, so a value is never the next flag); SEGB any segment.
SEGB="(\"[^\"]*\"|'[^']*'|\\$\\{\\{[^}]*\\}\\}|\\$\\([^()]*\\)|[^[:space:];&|()\"'\$]|\\$)"
SEG="(\"[^\"]*\"|'[^']*'|\\$\\{\\{[^}]*\\}\\}|\\$\\([^()]*\\)|[^-[:space:];&|()\"'\$]|\\$)"
GH_WORD="(${SEG}${SEGB}*)"
GH_FLAG="[[:space:]]+-{1,2}[[:alnum:]][[:alnum:]-]*(=${SEGB}*)?([[:space:]]+${GH_WORD})?"
RELEASE_USES='^(heavy-duty/ceremony/\.github/workflows/release\.yml@.+|\./\.github/workflows/release\.yml)$'

# glob_match PATTERN NAME → 0 when GitHub's filter glob matches: `*` within a
# path segment, `**` across them, `?` one character; everything else literal.
glob_match() {
  local glob="$1" name="$2" re="" c i=0 n="${#1}"
  while [ "$i" -lt "$n" ]; do
    c="${glob:i:1}"
    case "$c" in
      \*)
        if [ "${glob:i:2}" = '**' ]; then re="$re.*"; i=$((i + 2)); continue; fi
        re="${re}[^/]*" ;;
      \?) re="${re}[^/]" ;;
      [][\\.^\$+\(\)\{\}\|]) re="$re\\$c" ;;
      *) re="$re$c" ;;
    esac
    i=$((i + 1))
  done
  [[ "$name" =~ ^$re$ ]]
}

# branch_admitted FILTER-KIND PATTERNS... → 0 when a push to the default
# branch passes. `branches`: the last matching pattern decides, a `!` pattern
# excluding; `branches-ignore`: any match excludes.
branch_admitted() {
  local kind="$1" admitted=no p
  shift
  if [ "$kind" = branches-ignore ]; then
    for p in "$@"; do glob_match "$p" "$default_branch" && return 1; done
    return 0
  fi
  for p in "$@"; do
    case "$p" in
      '!'*) glob_match "${p#!}" "$default_branch" && admitted=no ;;
      *) glob_match "$p" "$default_branch" && admitted=yes ;;
    esac
  done
  [ "$admitted" = yes ]
}

# push_verdict FILE → ADMITTED | NONE (no push trigger) | FILTERED:<why> |
# PATHS:<key> — what a push of a merge to the default branch does to FILE.
push_verdict() {
  local file="$1" kind keys k
  kind="$(yq -r '.on | type' "$file")"
  case "$kind" in
    '!!str') [ "$(yq -r '.on' "$file")" = push ] && echo ADMITTED || echo NONE; return ;;
    '!!seq') grep -qx push <<<"$(yq -r '.on[]' "$file")" && echo ADMITTED || echo NONE; return ;;
    '!!map') ;;
    *) echo NONE; return ;;
  esac
  [ "$(yq -r '.on | has("push")' "$file")" = true ] || { echo NONE; return; }
  [ "$(yq -r '.on.push | type' "$file")" = '!!map' ] || { echo ADMITTED; return; }
  keys="$(yq -r '.on.push | keys | .[]' "$file")"
  for k in paths paths-ignore; do
    if grep -qx "$k" <<<"$keys"; then echo "PATHS:$k"; return; fi
  done
  local -a pats=()
  for k in branches branches-ignore; do
    grep -qx "$k" <<<"$keys" || continue
    mapfile -t pats < <(yq -r ".on.push.\"$k\" | (select(type == \"!!seq\") | .[]), (select(type == \"!!str\"))" "$file")
    if branch_admitted "$k" ${pats[@]+"${pats[@]}"}; then echo ADMITTED; else echo "FILTERED:$k excludes $default_branch"; fi
    return
  done
  if grep -qxE 'tags|tags-ignore' <<<"$keys"; then
    echo "FILTERED:a tags filter with no branches filter starts no branch push"
    return
  fi
  echo ADMITTED
}

strip_comments() { sed -e 's/^[[:space:]]*#.*$//' -e 's/[[:space:]]#.*$//' "$1"; }

# Every yq read below is of the file with its anchors resolved (explode), so
# `uses: *release` or a `<<:` merge reads as the value it stands for. An
# alias with no anchor makes the file unreadable, which fails below.
EXPLODED="$(mktemp -d)"
trap 'rm -rf "$EXPLODED"' EXIT
exploded() { # FILE → the path of FILE with its anchors resolved
  local out
  out="$EXPLODED/$(printf '%s' "$1" | tr '/' '_')"
  if [ ! -f "$out" ] && ! yq 'explode(.)' "$1" >"$out"; then
    rm -f "$out"
    return 1
  fi
  printf '%s\n' "$out"
}

shopt -s nullglob
files=()
[ -d "$workflows_dir" ] && files+=("$workflows_dir"/*.yml "$workflows_dir"/*.yaml)

failures=0
fail() { say "FAIL: $*"; failures=$((failures + 1)); }

on_push=() # "<track>\t<file>" for every release caller a merge's push starts
callers=0
caller_tokens=() # every release caller's file name and workflow name
for file in "${files[@]}"; do
  if ! yq -e '.' "$file" >/dev/null 2>&1 || ! ex="$(exploded "$file")"; then
    fail "$file: yq cannot read it, so its release calls cannot be counted"
    continue
  fi
  # The track is the path (`./`, `.` and `./apps/x/` normalised: one leading
  # `./` and any trailing `/` dropped, empty meaning `.`) and the tag prefix.
  # shellcheck disable=SC2016 # $path is yq's
  tracks="$(RELEASE_USES="$RELEASE_USES" yq -r '
    (.jobs // {}) | to_entries | .[]
    | select((.value.uses // "") | test(env(RELEASE_USES)))
    | ((.value.with.path // ".") | tostring | sub("^[.]/"; "") | sub("/+$"; "")) as $path
    | "path=" + (if $path == "" then "." else $path end)
      + " tag-prefix=" + ((.value.with."tag-prefix" // "") | tostring)' "$ex")"
  # A job-level `if:` on a release caller is an expression this check cannot
  # evaluate: it may skip the release merge's push, so it fails like a
  # paths filter does rather than being counted as a run.
  gated="$(RELEASE_USES="$RELEASE_USES" yq -r '
    (.jobs // {}) | to_entries | .[]
    | select((.value.uses // "") | test(env(RELEASE_USES)))
    | select(.value | has("if")) | .key' "$ex")"
  attributed=0
  [ -z "$tracks" ] || attributed="$(grep -c . <<<"$tracks")"
  # Every `uses:` of ceremony's release.yml in the text, in block or flow
  # style, wherever it sits. One that no job's uses: accounts for — a step,
  # a misindented job — is a call yq read differently from GitHub, or not at
  # all; either way the count below would be a guess.
  mentioned="$(strip_comments "$file" | grep -cE "(^|[{,])[[:space:]]*(-[[:space:]]+)?uses:[[:space:]]*[\"']?(heavy-duty/ceremony/\.github/workflows/release\.yml@|\./\.github/workflows/release\.yml)" || true)"
  if [ "$mentioned" -gt "$attributed" ]; then
    fail "$file: names ceremony's release.yml $mentioned time(s) but $attributed job uses: line(s) account for it — a call this check cannot attribute to a job"
  fi
  [ -n "$tracks" ] || continue
  callers=$((callers + 1))
  caller_tokens+=("$(basename "$file")")
  name="$(yq -r '.name // ""' "$ex")"
  [ -z "$name" ] || caller_tokens+=("$name")
  verdict="$(push_verdict "$ex")"
  case "$verdict" in
    ADMITTED)
      if [ -n "$gated" ]; then
        fail "$file: job(s) $(paste -sd ' ' - <<<"$gated") call release.yml under a job-level if:, which can skip a release merge — a release caller must not gate its release job"
        continue
      fi
      while IFS= read -r track; do
        on_push+=("$track"$'\t'"$file")
        say "$file: a release caller a push to $default_branch starts ($track)"
      done <<<"$tracks"
      ;;
    NONE) say "$file: calls release.yml but no push starts it — no release run on a merge" ;;
    FILTERED:*) say "$file: calls release.yml but its push trigger does not admit $default_branch (${verdict#FILTERED:}) — no release run on a merge" ;;
    PATHS:*) fail "$file: a ${verdict#PATHS:} filter on its push trigger can skip a release merge — a release caller must not filter by path" ;;
  esac
done

if [ "$callers" -eq 0 ]; then
  say "no caller of ceremony's release.yml under $workflows_dir — nothing to release, nothing to check"
elif [ "${#on_push[@]}" -eq 0 ]; then
  fail "no release caller is started by a push to $default_branch, so a release merge starts no release run"
else
  dupes="$(printf '%s\n' "${on_push[@]}" | cut -f1 | sort | uniq -d)"
  while IFS= read -r track; do
    [ -n "$track" ] || continue
    fail "two release callers start on one push for the same track ($track): $(printf '%s\n' "${on_push[@]}" | awk -F '\t' -v t="$track" '$1 == t { print $2 }' | paste -sd ' ' -) — one release merge would start two release runs"
  done <<<"$dupes"
fi

# The hand dispatches, forbidden where the merge raises push.
if [ "$driver" = crew ]; then
  for file in "${files[@]}"; do
    yq -e '.' "$file" >/dev/null 2>&1 || continue
    ex="$(exploded "$file")" || continue
    # shellcheck disable=SC2016 # $job is yq's
    while IFS= read -r found; do
      [ -n "$found" ] || continue
      fail "$file: $found — under driver=crew the merge raises push, so this hand dispatch starts its workflow a second time; remove it"
    done < <(yq -r '
      (.jobs // {}) | to_entries | .[] | .key as $job
      | (.value.with // {}) | to_entries | .[]
      | select(.key == "release_workflow" or .key == "post_merge_workflow")
      | select((.value // "") | tostring | length > 0)
      | "job " + $job + " passes " + .key + ": " + (.value | tostring)' "$ex")
    # Every step's `run:`, its continuation lines joined so a flag or the
    # name on the next line still reads as one command.
    runs="$(yq -r '(.jobs // {}) | .[] | (.steps // [])[] | (.run // "")' "$ex" |
      sed -e ':a' -e '/\\$/{N;s/\\\n[[:space:]]*/ /;ba' -e '}')"
    # Every step's `with:` values, one value per line (a github-script body
    # flattened onto its line), prefixed with the step's `uses:`.
    # shellcheck disable=SC2016 # $uses is yq's
    withs="$(yq -r '(.jobs // {}) | .[] | (.steps // [])[] | (.uses // "") as $uses
      | (.with // {}) | .[] | $uses + " " + (tostring | sub("\n"; " "))' "$ex")"
    [ "${#caller_tokens[@]}" -gt 0 ] || continue
    for token in "${caller_tokens[@]}"; do
      quoted="$(printf '%s' "$token" | sed 's/[][\.*^$+?(){}|/]/\\&/g')"
      # `gh workflow run`, with flags (-R, --ref, -f) and their values before
      # the name — never past a shell separator, so `gh workflow run ci.yml
      # && echo Release done` is not a dispatch of a caller named Release.
      if grep -qE "gh[[:space:]]+workflow[[:space:]]+run(${GH_FLAG})*[[:space:]]+[\"']?$quoted([\"'[:space:];&|)]|$)" <<<"$runs"; then
        fail "$file: a step runs \`gh workflow run $token\` — under driver=crew the merge's push already starts that release caller"
      fi
      if grep -qE "actions/workflows/[\"']?${quoted}[\"']?/dispatches" <<<"$runs"$'\n'"$withs"; then
        fail "$file: a step calls the dispatches API for $token — under driver=crew the merge's push already starts that release caller"
      fi
      # github-script and its kin: createWorkflowDispatch whose own argument
      # (the object literal, up to its first brace) names the caller as
      # workflow_id — not a mention anywhere else on the script's line.
      if grep -qE "createWorkflowDispatch[[:space:]]*\\([[:space:]]*\\{[^{}]*workflow_id[\"']?[[:space:]]*:[[:space:]]*${QUOTE_CLASS}${quoted}${QUOTE_CLASS}" <<<"$withs"; then
        fail "$file: a step's script calls createWorkflowDispatch for $token — under driver=crew the merge's push already starts that release caller"
      fi
      # A dispatch action handed the caller's file or name.
      if grep -qiE "^[^[:space:]]*dispatch[^[:space:]]*@[^[:space:]]+ [\"']?${quoted}[\"']?$" <<<"$withs"; then
        fail "$file: a dispatch action is handed $token — under driver=crew the merge's push already starts that release caller"
      fi
    done
  done
fi

if [ "$failures" -gt 0 ]; then
  say "$failures problem(s): one release merge must start exactly one release run (driver=$driver)"
  exit 1
fi
say "ok: one release merge starts exactly one release run (driver=$driver)"
