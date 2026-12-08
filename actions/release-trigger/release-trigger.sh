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
#      that `push` starts — zero and a merge ships nothing, two and it ships
#      twice; a caller nothing pushes (a scratch exercise) starts no run;
#   2. under driver=crew nothing dispatches a release run by hand.
# The per-merge half — a push-raising merge dispatches nothing — is
# labels-reconcile's, pinned in test/labels-reconcile.test.sh.
#
# Line-based on purpose, like the repository's other workflow guards: comments
# are stripped, and a shape it cannot read is reported rather than guessed.
#
# Usage: release-trigger.sh [workflows-dir] [labels-conf]
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib/driver.sh
. "$HERE/../../lib/driver.sh"

workflows_dir="${1:-${WORKFLOWS_DIR:-.github/workflows}}"
conf="${2:-${LABELS_CONF:-.github/labels.conf}}"

say() { printf 'release-trigger: %s\n' "$*"; }

driver=actions
if [ -f "$conf" ]; then
  driver="$(conf_driver "$conf")" || exit 2
fi

# strip_comments FILE → the file with YAML comments removed, line-aligned. A
# `#` opens a comment at the start of a line or after a blank; quoted `#`s in
# this family's workflows do not occur in the keys read here.
strip_comments() {
  sed -e 's/^[[:space:]]*#.*$//' -e 's/[[:space:]]#.*$//' "$1"
}

# triggers FILE → the workflow's trigger names, one per line, whatever the
# spelling: `on: push`, `on: [push, pull_request]`, or a block.
triggers() {
  strip_comments "$1" | awk '
    /^on:/ || /^"on":/ || /^true:/ {
      rest = $0; sub(/^[^:]*:[ \t]*/, "", rest)
      if (rest != "") {
        gsub(/[\[\]{} \t]/, "", rest)
        n = split(rest, parts, ",")
        for (i = 1; i <= n; i++) { k = parts[i]; sub(/:.*/, "", k); if (k != "") print k }
        exit
      }
      on = 1; next
    }
    on && /^[^ \t]/ { exit }
    on && /^  [A-Za-z_]/ { k = $0; sub(/^  /, "", k); sub(/:.*/, "", k); print k }
  '
}

# release_tracks FILE → one line per job that calls ceremony's release.yml:
# its track, `path=<path> tag-prefix=<prefix>` (the inputs' defaults: `.` and
# empty). A release track is what a caller per app is for (0.7.9), so two
# callers are a defect only when they release the same track.
release_tracks() {
  strip_comments "$1" | awk '
    function flush() {
      if (caller) printf "path=%s tag-prefix=%s\n", (path == "" ? "." : path), prefix
      caller = 0; path = ""; prefix = ""
    }
    /^jobs:/ { jobs = 1; next }
    jobs && /^[^ \t]/ { flush(); jobs = 0 }
    !jobs { next }
    /^  [A-Za-z0-9_-]+:[ \t]*$/ { flush(); next }
    /^    uses:[ \t]*/ {
      u = $0; sub(/^    uses:[ \t]*/, "", u); gsub(/["\047]/, "", u)
      if (u ~ /^heavy-duty\/ceremony\/\.github\/workflows\/release\.yml@/ || u == "./.github/workflows/release.yml") caller = 1
      next
    }
    /^      path:[ \t]*/ { v = $0; sub(/^      path:[ \t]*/, "", v); gsub(/["\047]/, "", v); path = v; next }
    /^      tag-prefix:[ \t]*/ { v = $0; sub(/^      tag-prefix:[ \t]*/, "", v); gsub(/["\047]/, "", v); prefix = v; next }
    END { flush() }
  '
}

shopt -s nullglob
files=()
[ -d "$workflows_dir" ] && files+=("$workflows_dir"/*.yml "$workflows_dir"/*.yaml)

failures=0
fail() { say "FAIL: $*"; failures=$((failures + 1)); }

on_push=() # "<track>\t<file>" for every release caller push starts
callers=0
caller_names=()
for file in "${files[@]}"; do
  tracks="$(release_tracks "$file")"
  [ -n "$tracks" ] || continue
  callers=$((callers + 1))
  if triggers "$file" | grep -qx push; then
    caller_names+=("$(basename "$file")")
    while IFS= read -r track; do
      on_push+=("$track"$'\t'"$file")
      say "$file: a release caller started by push ($track)"
    done <<<"$tracks"
  else
    say "$file: calls release.yml but no push starts it — no release run on a merge"
  fi
done

if [ "$callers" -eq 0 ]; then
  say "no caller of ceremony's release.yml under $workflows_dir — nothing to release, nothing to check"
elif [ "${#on_push[@]}" -eq 0 ]; then
  fail "no release caller is started by push, so a release merge starts no release run"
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
    while IFS=: read -r line_number text; do
      key="${text#"${text%%[![:space:]]*}"}"
      key="${key%%:*}"
      value="${text#*:}"
      value="$(sed -e 's/^[[:space:]]*//' -e 's/[[:space:]]*$//' <<<"$value")"
      case "$value" in "" | '""' | "''") continue ;; esac
      fail "$file:$line_number: $key: $value — under driver=crew the merge raises push, so this hand dispatch starts its workflow a second time; remove it"
    done < <(strip_comments "$file" | grep -nE '^[[:space:]]+(release_workflow|post_merge_workflow):' || true)
    for name in ${caller_names[@]+"${caller_names[@]}"}; do
      while IFS=: read -r line_number _; do
        fail "$file:$line_number: dispatches the release caller $name by hand — under driver=crew the merge's push already starts it"
      done < <(strip_comments "$file" | grep -nE "gh[[:space:]]+workflow[[:space:]]+run[[:space:]]+[\"']?$name([\"'[:space:]]|$)" || true)
    done
  done
fi

if [ "$failures" -gt 0 ]; then
  say "$failures problem(s): one release merge must start exactly one release run (driver=$driver)"
  exit 1
fi
say "ok: one release merge starts exactly one release run (driver=$driver)"
