#!/usr/bin/env bash
# shellcheck disable=SC2016 # the bash -c and awk programs expand in the child, not here
# Contract tests for actions/release-trigger (#652's trigger audit): one
# release merge starts exactly one release run. set -u, not -e: failures are
# the behaviour this harness inspects.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
. "$ROOT/test/harness.sh"

SCRIPT="$ROOT/actions/release-trigger/release-trigger.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

tree() { # $1 = name, rest = labels.conf lines
  local name="$1"
  shift
  mkdir -p "$TMP/$name/.github/workflows"
  printf '%s\n' 'panel=a b' 'triage-actors=t' "$@" >"$TMP/$name/.github/labels.conf"
}
guard() { (cd "$TMP/$1" && bash "$SCRIPT"); }

release_caller() { # $1 = file, $2 = trigger block lines, $3 = extra with: lines
  cat >"$1" <<EOF
# category: release
name: release
on:
$2
permissions:
  contents: write
jobs:
  release:
    uses: heavy-duty/ceremony/.github/workflows/release.yml@0.8.0
    with:
      version-source: file
$3
EOF
}
PUSH='  push:
    tags: ["**"]
    branches: [main]'

# ---- the shipped stub: one caller on push ------------------------------------
tree one driver=crew
release_caller "$TMP/one/.github/workflows/release.yml" "$PUSH" ""
check "the guide's release caller passes under driver=crew" 0 "ok: one release merge starts exactly one release run (driver=crew)" guard one
check "...naming the caller and its track" 0 "a release caller started by push (path=. tag-prefix=)" guard one

# ---- this repository's own tree --------------------------------------------------
check "ceremony's own workflows pass" 0 "ok: one release merge" \
  bash -c 'cd "$1" && bash "$2"' _ "$ROOT" "$SCRIPT"

# ---- no release at all --------------------------------------------------------
tree none
check "a repository with no release caller passes" 0 "nothing to release" guard none

# ---- zero runs: a caller nothing pushes -----------------------------------------
tree dispatch-only driver=crew
release_caller "$TMP/dispatch-only/.github/workflows/release.yml" '  workflow_dispatch:
    inputs:
      merged-sha: {type: string}' ""
check "a release caller only a dispatch starts fails" 1 "no release caller is started by push" guard dispatch-only

# ---- two runs: two callers on one track ------------------------------------------
tree two
release_caller "$TMP/two/.github/workflows/release.yml" "$PUSH" ""
release_caller "$TMP/two/.github/workflows/ship.yml" "on: push" ""
sed -i 's/^on:$//' "$TMP/two/.github/workflows/ship.yml"
check "two callers on one push for one track fail" 1 "two release callers start on one push for the same track (path=. tag-prefix=)" guard two
check "...naming both files" 1 "ship.yml" guard two

# ---- release tracks: one caller per track is legal (0.7.9) ----------------------
tree tracks
release_caller "$TMP/tracks/.github/workflows/release-site.yml" "$PUSH" "      path: apps/site
      tag-prefix: site-"
release_caller "$TMP/tracks/.github/workflows/release-admin.yml" "$PUSH" "      path: apps/admin
      tag-prefix: admin-"
check "one caller per release track passes" 0 "ok: one release merge" guard tracks

# ---- inline trigger spellings ---------------------------------------------------
tree inline
release_caller "$TMP/inline/.github/workflows/release.yml" "" ""
sed -i 's/^on:$/on: [push, workflow_dispatch]/' "$TMP/inline/.github/workflows/release.yml"
check "on: [push, ...] counts as started by push" 0 "a release caller started by push" guard inline

# ---- a commented-out caller is not a caller ------------------------------------
tree commented
release_caller "$TMP/commented/.github/workflows/release.yml" "$PUSH" ""
sed -i 's|^    uses: |    # uses: |' "$TMP/commented/.github/workflows/release.yml"
check "a commented-out uses: line calls nothing" 0 "nothing to release" guard commented

# ---- hand dispatches: forbidden under driver=crew, the mechanism under actions ---
sweep_caller() { # $1 = file, $2 = with: lines
  cat >"$1" <<EOF
# category: housekeeping
name: housekeeping
on:
  workflow_dispatch:
jobs:
  sweep:
    uses: heavy-duty/ceremony/.github/workflows/labels-sweep.yml@0.8.0
    with:
      pr_workflow_name: housekeeping
$2
EOF
}
tree crew-dispatch driver=crew
release_caller "$TMP/crew-dispatch/.github/workflows/release.yml" "$PUSH" ""
sweep_caller "$TMP/crew-dispatch/.github/workflows/housekeeping.yml" "      auto_merge_release: merge
      release_workflow: release.yml"
check "driver=crew: release_workflow on the sweep fails" 1 "housekeeping.yml:11: release_workflow: release.yml" guard crew-dispatch
tree crew-post driver=crew
release_caller "$TMP/crew-post/.github/workflows/release.yml" "$PUSH" ""
sweep_caller "$TMP/crew-post/.github/workflows/housekeeping.yml" "      post_merge_workflow: ci.yml"
check "driver=crew: post_merge_workflow on the sweep fails" 1 "post_merge_workflow: ci.yml" guard crew-post
tree crew-empty driver=crew
release_caller "$TMP/crew-empty/.github/workflows/release.yml" "$PUSH" ""
sweep_caller "$TMP/crew-empty/.github/workflows/housekeeping.yml" '      release_workflow: ""'
check "driver=crew: an empty release_workflow dispatches nothing and passes" 0 "ok:" guard crew-empty
tree crew-gh driver=crew
release_caller "$TMP/crew-gh/.github/workflows/release.yml" "$PUSH" ""
cat >"$TMP/crew-gh/.github/workflows/after.yml" <<'EOF'
name: after
on: workflow_dispatch
jobs:
  go:
    runs-on: ubuntu-latest
    steps:
      - run: gh workflow run release.yml -f merged-sha=abc
EOF
check "driver=crew: a gh workflow run of the release caller fails" 1 "after.yml:7: dispatches the release caller release.yml by hand" guard crew-gh
tree actions-dispatch driver=actions
release_caller "$TMP/actions-dispatch/.github/workflows/release.yml" "$PUSH" ""
sweep_caller "$TMP/actions-dispatch/.github/workflows/housekeeping.yml" "      auto_merge_release: merge
      release_workflow: release.yml"
check "driver=actions: release_workflow is the one run a GITHUB_TOKEN merge gets, and passes" 0 "ok:" guard actions-dispatch
tree no-driver
release_caller "$TMP/no-driver/.github/workflows/release.yml" "$PUSH" ""
sweep_caller "$TMP/no-driver/.github/workflows/housekeeping.yml" "      release_workflow: release.yml"
check "no driver line is driver=actions" 0 "(driver=actions)" guard no-driver
tree bad-driver driver=both
check "a malformed driver= is refused" 2 "driver=both" guard bad-driver

summary
