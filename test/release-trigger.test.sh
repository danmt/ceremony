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
guard() { (cd "$TMP/$1" && DEFAULT_BRANCH=main bash "$SCRIPT"); }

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
check "...naming the caller and its track" 0 "a release caller a push to main starts (path=. tag-prefix=)" guard one

# ---- this repository's own tree --------------------------------------------------
check "ceremony's own workflows pass" 0 "ok: one release merge" \
  bash -c 'cd "$1" && DEFAULT_BRANCH=main bash "$2"' _ "$ROOT" "$SCRIPT"

# ---- no release at all --------------------------------------------------------
tree none
check "a repository with no release caller passes" 0 "nothing to release" guard none

# ---- zero runs: a caller nothing pushes -----------------------------------------
tree dispatch-only driver=crew
release_caller "$TMP/dispatch-only/.github/workflows/release.yml" '  workflow_dispatch:
    inputs:
      merged-sha: {type: string}' ""
check "a release caller only a dispatch starts fails" 1 "no release caller is started by a push to main" guard dispatch-only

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
check "on: [push, ...] counts as started by push" 0 "a release caller a push to main starts" guard inline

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
check "driver=crew: release_workflow on the sweep fails" 1 "job sweep passes release_workflow: release.yml" guard crew-dispatch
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
check "driver=crew: a gh workflow run of the release caller fails" 1 "after.yml: a step runs \`gh workflow run release.yml\`" guard crew-gh
tree actions-dispatch driver=actions
release_caller "$TMP/actions-dispatch/.github/workflows/release.yml" "$PUSH" ""
sweep_caller "$TMP/actions-dispatch/.github/workflows/housekeeping.yml" "      auto_merge_release: merge
      release_workflow: release.yml"
check "driver=actions: release_workflow is the one run a GITHUB_TOKEN merge gets, and passes" 0 "ok:" guard actions-dispatch
tree no-driver
release_caller "$TMP/no-driver/.github/workflows/release.yml" "$PUSH" ""
sweep_caller "$TMP/no-driver/.github/workflows/housekeeping.yml" "      release_workflow: release.yml"
check "no driver line is driver=actions" 0 "(driver=actions)" guard no-driver
# ---- round 1: the shapes a line reader missed ----------------------------------
# Four-space indentation: two callers still count as two.
tree four
for f in release.yml ship.yml; do
  cat >"$TMP/four/.github/workflows/$f" <<'EOF'
name: release
on:
    push:
        branches: [main]
jobs:
    release:
        uses: heavy-duty/ceremony/.github/workflows/release.yml@0.8.0
        with:
            version-source: file
EOF
done
check "four-space indentation: two callers on one push still fail" 1 "two release callers start on one push for the same track" guard four
# Push filters that start no run on a merge to the default branch.
filtered() { # $1 = name, $2 = push block
  tree "$1"
  release_caller "$TMP/$1/.github/workflows/release.yml" "$2" ""
}
filtered tags-only '  push:
    tags: ["v*"]'
check "a tags-only push filter starts no run on a merge: fail" 1 "a tags filter with no branches filter" guard tags-only
filtered other-branch '  push:
    branches: [release/*]'
check "a branches filter excluding the default branch: fail" 1 "branches excludes main" guard other-branch
filtered ignored '  push:
    branches-ignore: [main]'
check "branches-ignore naming the default branch: fail" 1 "branches-ignore excludes main" guard ignored
filtered negated '  push:
    branches: ["**", "!main"]'
check "a negated pattern after a match excludes: fail" 1 "branches excludes main" guard negated
filtered globbed '  push:
    branches: ["ma*"]'
check "a glob admitting the default branch passes" 0 "ok:" guard globbed
filtered paths '  push:
    branches: [main]
    paths: ["src/**"]'
check "a paths filter can skip a release merge: fail" 1 "a paths filter on its push trigger can skip a release merge" guard paths
filtered bare '  push:'
check "a bare push trigger admits every branch" 0 "ok:" guard bare
# A release.yml call no job accounts for.
tree stray
release_caller "$TMP/stray/.github/workflows/release.yml" "$PUSH" ""
cat >"$TMP/stray/.github/workflows/odd.yml" <<'EOF'
name: odd
on: push
jobs:
  build:
    runs-on: ubuntu-latest
    steps:
      - uses: heavy-duty/ceremony/.github/workflows/release.yml@0.8.0
EOF
check "a release.yml uses: no job accounts for fails" 1 "odd.yml: names ceremony's release.yml 1 time(s) but 0 job uses: line(s)" guard stray
tree mention
release_caller "$TMP/mention/.github/workflows/release.yml" "$PUSH" ""
cat >"$TMP/mention/.github/workflows/ci.yml" <<'EOF'
name: ci
on: pull_request
jobs:
  fixture:
    runs-on: ubuntu-latest
    steps:
      - run: |
          printf '%s\n' '    uses: heavy-duty/ceremony/.github/workflows/release.yml@0.0.0' > x.yml
EOF
check "a release.yml inside a run string is not a call" 0 "ok:" guard mention
tree broken
release_caller "$TMP/broken/.github/workflows/release.yml" "$PUSH" ""
printf 'name: [unclosed\n' >"$TMP/broken/.github/workflows/bad.yml"
check "a workflow yq cannot read fails, never passes silently" 1 "bad.yml: yq cannot read it" guard broken
# driver=crew hand dispatches in the shapes a line reader missed.
tree flow driver=crew
release_caller "$TMP/flow/.github/workflows/release.yml" "$PUSH" ""
cat >"$TMP/flow/.github/workflows/housekeeping.yml" <<'EOF'
name: housekeeping
on: workflow_dispatch
jobs:
  sweep:
    uses: heavy-duty/ceremony/.github/workflows/labels-sweep.yml@0.8.0
    with: {pr_workflow_name: housekeeping, release_workflow: release.yml}
EOF
check "driver=crew: a flow-mapping release_workflow fails" 1 "job sweep passes release_workflow: release.yml" guard flow
tree by-name driver=crew
release_caller "$TMP/by-name/.github/workflows/ship.yml" "$PUSH" ""
cat >"$TMP/by-name/.github/workflows/after.yml" <<'EOF'
name: after
on: workflow_dispatch
jobs:
  go:
    runs-on: ubuntu-latest
    steps:
      - run: |
          echo next
          gh workflow run "release" --ref main
EOF
check "driver=crew: gh workflow run by the caller's name fails" 1 "a step runs \`gh workflow run release\`" guard by-name
tree api driver=crew
release_caller "$TMP/api/.github/workflows/release.yml" "$PUSH" ""
cat >"$TMP/api/.github/workflows/after.yml" <<'EOF'
name: after
on: workflow_dispatch
jobs:
  go:
    runs-on: ubuntu-latest
    steps:
      - run: gh api -X POST repos/o/r/actions/workflows/release.yml/dispatches -f ref=main
EOF
check "driver=crew: the dispatches API on the caller fails" 1 "calls the dispatches API for release.yml" guard api
# after_steps TREE STEP-LINES — a workflow_dispatch workflow beside a pushed
# release caller, its one job's steps given.
after_steps() {
  tree "$1" driver=crew
  release_caller "$TMP/$1/.github/workflows/release.yml" "$PUSH" ""
  {
    printf '%s\n' 'name: after' 'on: workflow_dispatch' 'jobs:' '  go:' \
      '    runs-on: ubuntu-latest' '    steps:'
    printf '%s\n' "$2"
  } >"$TMP/$1/.github/workflows/after.yml"
}
after_steps flags-first '      - run: gh workflow run -R "$GITHUB_REPOSITORY" release.yml'
check "driver=crew: -R before the caller's file still fails" 1 "a step runs \`gh workflow run release.yml\`" guard flags-first
after_steps ref-first '      - run: gh workflow run --ref main release.yml -f sha=abc'
check "driver=crew: --ref before the caller's file still fails" 1 "a step runs \`gh workflow run release.yml\`" guard ref-first
after_steps continued '      - run: |
          gh workflow run \
            --ref main \
            release.yml'
check "driver=crew: a dispatch continued over lines still fails" 1 "a step runs \`gh workflow run release.yml\`" guard continued
after_steps other-wf '      - run: gh workflow run -R "$GITHUB_REPOSITORY" --ref main ci.yml -f note=x'
check "driver=crew: dispatching another workflow, flags first, passes" 0 "ok:" guard other-wf
after_steps script-dispatch "      - uses: actions/github-script@v7
        with:
          script: |
            await github.rest.actions.createWorkflowDispatch({
              owner: context.repo.owner, repo: context.repo.repo,
              workflow_id: 'release.yml', ref: 'main',
            })"
check "driver=crew: github-script createWorkflowDispatch of the caller fails" 1 "createWorkflowDispatch for release.yml" guard script-dispatch
after_steps script-request "      - uses: actions/github-script@v7
        with:
          script: |
            await github.request('POST /repos/{owner}/{repo}/actions/workflows/release.yml/dispatches', {ref: 'main'})"
check "driver=crew: github-script calling the dispatches API fails" 1 "calls the dispatches API for release.yml" guard script-request
after_steps script-other "      - uses: actions/github-script@v7
        with:
          script: |
            await github.rest.actions.createWorkflowDispatch({ owner: 'o', repo: 'r', workflow_id: 'ci.yml', ref: 'main' })"
check "driver=crew: github-script dispatching another workflow passes" 0 "ok:" guard script-other
after_steps dispatch-action "      - uses: benc-uk/workflow-dispatch@v1
        with:
          workflow: release.yml"
check "driver=crew: a dispatch action handed the caller fails" 1 "a dispatch action is handed release.yml" guard dispatch-action
after_steps download-artifact "      - uses: dawidd6/action-download-artifact@v6
        with:
          workflow: release.yml"
check "driver=crew: an action that only reads the caller's runs passes" 0 "ok:" guard download-artifact
tree spaced driver=crew
cat >"$TMP/spaced/.github/workflows/ship.yml" <<EOF
name: Release Train
on:
$PUSH
jobs:
  release:
    uses: heavy-duty/ceremony/.github/workflows/release.yml@0.8.0
EOF
cat >"$TMP/spaced/.github/workflows/after.yml" <<'EOF'
name: after
on: workflow_dispatch
jobs:
  go:
    runs-on: ubuntu-latest
    steps:
      - run: gh workflow run "Release Train"
EOF
check "driver=crew: a caller name with a space is matched whole" 1 "a step runs \`gh workflow run Release Train\`" guard spaced

# The flag group stops at the command: a caller named in a later command on
# the same line is no dispatch of it, and consumer CI cannot waive a false red.
tree chained driver=crew
release_caller "$TMP/chained/.github/workflows/release.yml" "$PUSH" ""
sed -i 's/^name: release$/name: Release/' "$TMP/chained/.github/workflows/release.yml"
cat >"$TMP/chained/.github/workflows/after.yml" <<'EOF'
name: after
on: workflow_dispatch
jobs:
  go:
    runs-on: ubuntu-latest
    steps:
      - run: gh workflow run ci.yml --ref main && echo Release done
      - run: gh workflow run --ref main ci.yml; echo Release
      - run: gh workflow run -R "$GITHUB_REPOSITORY" ci.yml | tee Release
EOF
check "driver=crew: a caller's name after &&, ; or | is no dispatch" 0 "ok:" guard chained
after_steps quoted-flag '      - run: gh workflow run -f "note=a b" --ref=main release.yml'
check "driver=crew: quoted and =-joined flag values before the caller still fail" 1 "a step runs \`gh workflow run release.yml\`" guard quoted-flag
# Real flag values: an Actions expression, a command substitution and a
# quote inside one word. Each is one value, and the caller after it is still
# a dispatch.
after_steps expr-ref '      - run: gh workflow run --ref ${{ github.ref_name }} release.yml'
check "driver=crew: --ref \${{ … }} before the caller still fails" 1 "a step runs \`gh workflow run release.yml\`" guard expr-ref
after_steps expr-field '      - run: gh workflow run -f version=${{ inputs.version }} release.yml'
check "driver=crew: -f k=\${{ … }} before the caller still fails" 1 "a step runs \`gh workflow run release.yml\`" guard expr-field
after_steps subst-field '      - run: gh workflow run -f sha=$(git rev-parse HEAD) release.yml'
check "driver=crew: -f k=\$( … ) before the caller still fails" 1 "a step runs \`gh workflow run release.yml\`" guard subst-field
after_steps midquote-field '      - run: gh workflow run -f notes="hello world" -R "$GITHUB_REPOSITORY" release.yml'
check "driver=crew: -f k=\"a b\" (a quote mid-word) before the caller still fails" 1 "a step runs \`gh workflow run release.yml\`" guard midquote-field
after_steps expr-chained '      - run: gh workflow run --ref ${{ github.ref_name }} ci.yml && echo release.yml'
check "driver=crew: an expression value does not carry the match past &&" 0 "ok:" guard expr-chained
after_steps script-mention "      - uses: actions/github-script@v7
        with:
          script: |
            await github.rest.actions.createWorkflowDispatch({ owner: 'o', repo: 'r', workflow_id: 'ci.yml', ref: 'main' })
            const next = 'release.yml'; core.info(next)"
check "driver=crew: a script naming the caller outside the dispatch call passes" 0 "ok:" guard script-mention
after_steps script-two "      - uses: actions/github-script@v7
        with:
          script: |
            await github.rest.actions.createWorkflowDispatch({ owner: 'o', repo: 'r', workflow_id: 'ci.yml', ref: 'main' })
            await github.rest.actions.createWorkflowDispatch({ owner: 'o', repo: 'r', ref: 'main', workflow_id: \"release.yml\" })"
check "driver=crew: a second createWorkflowDispatch naming the caller still fails" 1 "createWorkflowDispatch for release.yml" guard script-two

# The optional shapes: a gated release job, path spelling, YAML anchors.
tree gated
release_caller "$TMP/gated/.github/workflows/release.yml" "$PUSH" ""
sed -i 's|^    uses: heavy-duty|    if: github.actor != '"'"'bot'"'"'\n    uses: heavy-duty|' "$TMP/gated/.github/workflows/release.yml"
check "a job-level if: on a pushed release caller fails, never counts as a run" 1 "under a job-level if:" guard gated
tree spelled
cat >"$TMP/spelled/.github/workflows/release.yml" <<EOF
on:
$PUSH
jobs:
  a:
    uses: heavy-duty/ceremony/.github/workflows/release.yml@0.8.0
    with: {path: ./}
  b:
    uses: heavy-duty/ceremony/.github/workflows/release.yml@0.8.0
    with: {path: .}
EOF
check "./ and . are one track: two callers on it fail" 1 "same track (path=. tag-prefix=)" guard spelled
tree anchored
cat >"$TMP/anchored/.github/workflows/release.yml" <<EOF
on:
$PUSH
jobs:
  a:
    uses: &rel heavy-duty/ceremony/.github/workflows/release.yml@0.8.0
  b:
    uses: *rel
EOF
check "a release caller behind a YAML alias is counted" 1 "same track (path=. tag-prefix=)" guard anchored
tree dangling
printf '%s\n' 'on: push' 'jobs:' '  a:' '    uses: *nowhere' >"$TMP/dangling/.github/workflows/release.yml"
check "an alias with no anchor fails, never passes" 1 "yq cannot read it" guard dangling

tree no-branch
release_caller "$TMP/no-branch/.github/workflows/release.yml" "$PUSH" ""
check "no DEFAULT_BRANCH and no origin/HEAD is a usage error" 2 "set DEFAULT_BRANCH" \
  bash -c 'cd "$1" && env -u DEFAULT_BRANCH bash "$2"' _ "$TMP/no-branch" "$SCRIPT"

tree bad-driver driver=both
check "a malformed driver= is refused" 2 "driver=both" guard bad-driver

summary
