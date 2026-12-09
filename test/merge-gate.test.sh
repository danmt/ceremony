#!/usr/bin/env bash
# Contract tests for the maintainer merge gate (#652): labels.conf's
# maintainer=, maintainer_merge= and maintainer_merge_release= readers, the
# pure decision in lib/merge-gate.sh, and bin/ceremony-merge-gate against a
# stubbed gh. set -u, not -e: failures are behavior for the harness to inspect.
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
. "$ROOT/test/harness.sh"
# shellcheck source=lib/merge-gate.sh
. "$ROOT/lib/merge-gate.sh"

CMD="$ROOT/bin/ceremony-merge-gate"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

conf() { printf '%s\n' "panel=a b" "triage-actors=t" "$@" >"$TMP/labels.conf"; }
settings() { # → the three values, after conf_merge_settings
  conf_merge_settings "$TMP/labels.conf" || return
  printf 'maintainers=%s merge=%s release=%s\n' "${MAINTAINERS[*]-}" "$MAINTAINER_MERGE" "$MAINTAINER_MERGE_RELEASE"
}

# --- the settings -------------------------------------------------------------

conf
check "no lines: nobody, both dials off" 0 "maintainers= merge=off release=off" settings
conf "maintainer=maint-bot"
check "a maintainer alone opens nothing" 0 "maintainers=maint-bot merge=off release=off" settings
conf "maintainer=maint-bot" "maintainer_merge=squash"
check "maintainer_merge alone opens ordinary PRs" 0 "merge=squash release=off" settings
conf "maintainer=maint-bot" "maintainer_merge_release=merge"
check "maintainer_merge_release alone opens release PRs" 0 "merge=off release=merge" settings
conf "maintainer=maint-bot danmt" "maintainer_merge=rebase" "maintainer_merge_release=rebase"
check "several maintainers, both dials" 0 "maintainers=maint-bot danmt merge=rebase release=rebase" settings
conf "maintainer=maint-bot" "maintainer_merge="
check "an empty dial is off" 0 "merge=off" settings
conf "maintainer=maint-bot" "maintainer_merge=on"
check "a value outside the closed set is refused" 1 "maintainer_merge must be one of: off, merge, squash, rebase (got 'on')" settings
conf "maintainer=maint-bot" "maintainer_merge_release=yes"
check "...for the release dial too" 1 "maintainer_merge_release must be one of" settings
conf "maintainer_merge=squash"
check "a dial on with no maintainer is refused" 1 "no maintainer= line names the maintainer" settings
conf "maintainer=maint-bot" "maintainer_merge=squash" "maintainer_merge=merge"
check "a duplicate dial is refused" 1 "duplicate maintainer_merge= line" settings
conf "maintainer=maint-bot" "maintainer=other"
check "a duplicate maintainer= line is refused" 1 "duplicate maintainer= line" settings
conf "maintainer=maint_bot"
check "a malformed login is refused" 1 "malformed maintainer login 'maint_bot'" settings
conf "maintainer_merge_releasex=merge" "maintainer=m" "maintainer_merge=off"
check "a longer key is not the release dial" 0 "release=off" settings

# --- the decision ---------------------------------------------------------------

conf "maintainer=maint-bot" "maintainer_merge=squash" "maintainer_merge_release=off"
conf_merge_settings "$TMP/labels.conf"
gate() { # SENDER LABELS(;-separated) [PR_STATE DRAFT HEAD APPROVED]
  SENDER="$1" LABELS="$(tr ';' '\n' <<<"$2")" PR_STATE="${3-open}" DRAFT="${4-false}" \
    HEAD_SHA="${5-H1}" APPROVED_SHA="${6-H1}" merge_gate_decide
}
check "the maintainer on a converged ordinary PR merges with the dial's method" 0 "MERGE	maintainer_merge	squash" \
  gate maint-bot 'state:needs-human;enhancement'
check "another identity is refused" 0 "REFUSE	maintainer_merge	squash	someone is not this repository's maintainer" \
  gate someone 'state:needs-human'
check "no sender is refused" 0 "(nobody) is not this repository's maintainer" gate '' 'state:needs-human'
check "a release PR reads the release dial, which is off" 0 "REFUSE	maintainer_merge_release	off	maintainer_merge_release is off: the operator merges" \
  gate maint-bot 'state:needs-human;release'
check "a PR not at state:needs-human is refused" 0 "not at state:needs-human" gate maint-bot 'state:needs-review'
check "a closed PR is refused" 0 "the pull request is closed, not open" gate maint-bot 'state:needs-human' closed
check "a draft is refused" 0 "the pull request is a draft" gate maint-bot 'state:needs-human' open true
check "a push since the approval is refused" 0 "approved H0 but the head is now H1" \
  gate maint-bot 'state:needs-human' open false H1 H0
check "the head the maintainer judged merges" 0 "MERGE" gate maint-bot 'state:needs-human' open false H1 H1
check "an approval naming no head is refused, never read as any head" 0 "names no head" \
  gate maint-bot 'state:needs-human' open false H1 ''
check "the label match is whole: release-flow is not release" 0 "MERGE	maintainer_merge	squash" \
  gate maint-bot 'state:needs-human;release-flow'

conf "maintainer=maint-bot" "maintainer_merge_release=merge"
conf_merge_settings "$TMP/labels.conf"
check "the release dial alone merges release PRs" 0 "MERGE	maintainer_merge_release	merge" gate maint-bot 'state:needs-human;release'
check "...and never ordinary ones" 0 "REFUSE	maintainer_merge	off" gate maint-bot 'state:needs-human'

conf
conf_merge_settings "$TMP/labels.conf"
check "the default conf refuses everyone" 0 "REFUSE" gate maint-bot 'state:needs-human'

# --- the command ------------------------------------------------------------------

mkdir -p "$TMP/bin" "$TMP/fix"
cat >"$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = api ] || exit 64
if [ -f "$GH_FIX/pull.err" ]; then cat "$GH_FIX/pull.err" >&2; exit 1; fi
cat "$GH_FIX/pull.json"
STUB
chmod +x "$TMP/bin/gh"
pull() { printf '%s' "$1" >"$TMP/fix/pull.json"; rm -f "$TMP/fix/pull.err"; }
run_gate() { env PATH="$TMP/bin:$PATH" GH_FIX="$TMP/fix" LABELS_CONF="$TMP/labels.conf" bash "$CMD" "$@"; }
# Every call names the head it judged unless a row is about --head itself.

conf "maintainer=maint-bot" "maintainer_merge=squash"
pull '{"state":"open","draft":false,"head":{"sha":"H1"},"labels":[{"name":"state:needs-human"}]}'
check "the command answers merge with exit 0" 0 "ceremony-merge-gate: merge: merge-approved by maint-bot under maintainer_merge=squash" \
  run_gate --repo o/r --pr 3 --sender maint-bot --head H1
json() { run_gate --repo o/r --pr 3 --sender maint-bot --head H1 --format json | jq -r "$1"; }
check "--format json carries the verdict" 0 "merge" json .verdict
check "...the setting" 0 "maintainer_merge" json .setting
check "...the method to merge with" 0 "squash" json .method
check "...and the head to merge with (the merge API's sha)" 0 "H1" json .head_sha
check "a refusal exits 1" 1 "ceremony-merge-gate: refuse: intruder is not" run_gate --repo o/r --pr 3 --sender intruder --head H1
check "a stale --head exits 1" 1 "approved H0" run_gate --repo o/r --pr 3 --sender maint-bot --head H0
pull '{"state":"open","draft":true,"head":{"sha":"H1"},"labels":[{"name":"state:needs-human"}]}'
check "the draft fact comes from the PR" 1 "is a draft" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
printf 'gh: Server Error (HTTP 502)\n' >"$TMP/fix/pull.err"
check "an unreadable PR is no verdict (exit 2)" 2 "cannot read pull request #3" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
pull '{"state":"open","head":{"sha":"H1"},"labels":[]}'
check "a PR missing its facts is no verdict" 2 "missing its state, draft or head" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
conf "maintainer_merge=squash"
check "a malformed conf is no verdict" 2 "cannot read the merge settings" run_gate --repo o/r --pr 3 --sender maint-bot --head H1
conf "maintainer=maint-bot"
check "--sender is required" 2 "--sender is required" run_gate --repo o/r --pr 3
check "--head is required" 2 "--head is required" run_gate --repo o/r --pr 3 --sender maint-bot
check "--pr must be a number" 2 "--pr must be" run_gate --repo o/r --pr x --sender maint-bot --head H1

printf '\nmerge-gate: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
