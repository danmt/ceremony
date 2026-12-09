#!/usr/bin/env bash
# lib/release-guard.sh — the release guard's decision, pure (#652).
#
# Sourced, never executed. No git, no gh: the caller reads each version file
# at the pull request's merge base and at its head and hands the pairs in.
#
# The rule: a pull request that turns a version into a release must carry the
# `release` label, so a version bump never becomes a release by accident.
# "Turns into a release" is the merge door's own reading (lib/decide.sh rows
# 5 and 6): the head's version is not a dev tree, and it differs from the
# base's. Merged unlabelled, that pull request is decide.sh's refusal on main
# — a red run after the merge, with nothing shipped; the guard moves the
# refusal onto the pull request, before the merge.
#
# One direction only, on purpose. A `release` label on a pull request that
# releases nothing is decide.sh's legitimate row 1 — work ON the release
# machinery — and refusing it here would contradict the door.

# shellcheck source=lib/conf-setting.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/conf-setting.sh"

conf_version_files() { # $1 = conf → the guard's version files, one per line
  # version_file= names the file each release track's version lives in,
  # relative to the repository root; several, space-separated, for a
  # repository with release tracks. Absent or empty means VERSION. A path
  # ending in package.json is read through its version field. A path is
  # refused rather than normalized: one that escapes the tree, or carries a
  # character the contents API would need escaped, is a typo to fix, and a
  # guard that guesses at its own input is not a guard.
  local value path
  local -a paths=()
  value="$(conf_setting "$1" version_file)" || return
  read -r -a paths <<<"$value"
  [ "${#paths[@]}" -gt 0 ] || paths=(VERSION)
  for path in "${paths[@]}"; do
    case "$path" in
      /* | *..* | *[!A-Za-z0-9._/-]* | */ | *//*)
        echo "settings: malformed version_file path '$path' in $1 (a relative path of [A-Za-z0-9._/-])" >&2
        return 1
        ;;
    esac
    printf '%s\n' "$path"
  done
}

release_guard_decide() { # stdin: path|base|head per version file; $1 = labelled yes|no
  # → stdout: "success|failure<TAB>title<TAB>summary"
  # An empty base is a file new on this pull request; an empty head is a
  # file the pull request deletes, which releases nothing. The separator is
  # `|`, not a tab: a tab is IFS whitespace, so an empty field between two
  # tabs would collapse and shift the head into the base.
  local labelled="${1:?release_guard_decide: labelled yes|no required}"
  local path base head releasing="" detail=""
  while IFS='|' read -r path base head; do
    [ -n "$path" ] || continue
    [ -n "$head" ] || continue
    [ "$head" != "$base" ] || continue
    case "$head" in *-dev) continue ;; esac
    releasing="${releasing:+$releasing, }$path"
    detail="${detail:+$detail; }$path ${base:-(new)} → $head"
  done
  # shellcheck disable=SC2016 # the backticks are Markdown in the check's summary
  if [ -z "$releasing" ]; then
    printf 'success\tno release\tNo version file turns into a release on this pull request.\n'
  elif [ "$labelled" = yes ]; then
    printf 'success\trelease, labelled\t%s, and the pull request carries the `release` label.\n' "$detail"
  else
    printf 'failure\trelease without the release label\t%s, but the pull request has no `release` label. Merged like this, the release door refuses it on main and ships nothing. Add the `release` label, or keep the version a -dev tree.\n' "$detail"
  fi
}
