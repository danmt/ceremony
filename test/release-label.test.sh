#!/usr/bin/env bash
# Contract tests for the release guard (#652): lib/release-guard.sh's pure
# decision and version_file= reader, actions/release-label's command against
# a stubbed gh, the housekeeping job that runs it, and the settings lines
# every conf parser must skip. No network and no pull request are involved.
# set -u, not -e: failures are behavior for the harness to inspect.
# shellcheck disable=SC2016 # single-quoted "$..." and backticks are literal on purpose
set -u

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=test/harness.sh
. "$ROOT/test/harness.sh"
# shellcheck source=lib/release-guard.sh
. "$ROOT/lib/release-guard.sh"

CMD="$ROOT/actions/release-label/release-label.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT

# --- the decision ------------------------------------------------------------

decide() { # $1 = labelled, rest = path|base|head rows
  local labelled="$1"
  shift
  printf '%s\n' "$@" | release_guard_decide "$labelled"
}

check "an unchanged dev version releases nothing" 0 "success	no release" \
  decide no 'VERSION|0.8.0-dev|0.8.0-dev'
check "a dev renumber releases nothing" 0 "success	no release" \
  decide no 'VERSION|0.8.0-dev|0.9.0-dev'
check "the post-release re-arm releases nothing" 0 "success	no release" \
  decide no 'VERSION|0.8.0|0.8.1-dev'
check "dropping -dev without the label fails" 0 "failure	release without the release label" \
  decide no 'VERSION|0.8.0-dev|0.8.0'
check "...and names the transition" 0 "VERSION 0.8.0-dev → 0.8.0" \
  decide no 'VERSION|0.8.0-dev|0.8.0'
check "...and says what fixes it" 0 'Add the `release` label' \
  decide no 'VERSION|0.8.0-dev|0.8.0'
check "dropping -dev with the label passes" 0 "success	release, labelled" \
  decide yes 'VERSION|0.8.0-dev|0.8.0'
check "a bare-to-bare bump is a release too (the door's row 5)" 0 "failure" \
  decide no 'VERSION|0.8.0|0.8.1'
check "an rc is a release" 0 "failure" \
  decide no 'VERSION|0.8.0-rc1-dev|0.8.0-rc1'
check "a new bare version file is a release" 0 "VERSION (new) → 1.0.0" \
  decide no 'VERSION||1.0.0'
check "a deleted version file releases nothing" 0 "success	no release" \
  decide no 'VERSION|0.8.0-dev|'
check "the release label on a non-release passes (work on the release machinery)" 0 "success	no release" \
  decide yes 'VERSION|0.8.0-dev|0.8.0-dev'
check "one releasing track of two fails unlabelled, naming that track" 0 "failure	release without the release label	apps/admin/VERSION 2.0.0-dev → 2.0.0," \
  decide no 'VERSION|0.8.0-dev|0.8.0-dev' 'apps/admin/VERSION|2.0.0-dev|2.0.0'
check_absent "...and not the track that stays dev" 0 "VERSION 0.8.0-dev" \
  decide no 'VERSION|0.8.0-dev|0.8.0-dev' 'apps/admin/VERSION|2.0.0-dev|2.0.0'
check "the labelled argument is required" 127 "labelled yes|no required" \
  bash -c '. "$1"; release_guard_decide </dev/null' _ "$ROOT/lib/release-guard.sh"

# --- version_file= -----------------------------------------------------------

conf() { printf '%s\n' "panel=a b" "triage-actors=t" "$@" >"$TMP/labels.conf"; }

conf
check "no version_file= line reads VERSION" 0 "VERSION" conf_version_files "$TMP/labels.conf"
conf "version_file="
check "an empty version_file= reads VERSION" 0 "VERSION" conf_version_files "$TMP/labels.conf"
conf "version_file=package.json"
check "version_file= names the file" 0 "package.json" conf_version_files "$TMP/labels.conf"
conf "version_file=VERSION apps/admin/VERSION"
check "several paths, one per release track" 0 "$(printf 'VERSION\napps/admin/VERSION')" \
  conf_version_files "$TMP/labels.conf"
conf "version_file=VERSION" "version_file=package.json"
check "a duplicate version_file= line is refused" 1 "duplicate version_file= line" \
  conf_version_files "$TMP/labels.conf"
for bad in /VERSION ../VERSION 'VER SION?x' 'apps/' 'a//VERSION' 'a?b'; do
  conf "version_file=$bad"
  check "a malformed path is refused: $bad" 1 "malformed version_file path" \
    conf_version_files "$TMP/labels.conf"
done
check "a missing conf is refused" 1 "missing config" conf_version_files "$TMP/nope.conf"

# --- the command, against a stubbed gh ----------------------------------------

# Each `gh api <endpoint>` reads $GH_FIX/<endpoint with / ? = . & made _>:
# .out is the payload, .err a failure's stderr (exit 1); no file is a 404.
mkdir -p "$TMP/bin"
cat >"$TMP/bin/gh" <<'STUB'
#!/usr/bin/env bash
[ "$1" = api ] || { echo "stub gh: only api" >&2; exit 64; }
shift
endpoint=""
while [ $# -gt 0 ]; do
  case "$1" in
    -H) shift 2 ;;
    -*) shift ;;
    *) endpoint="$1"; shift ;;
  esac
done
key="$(printf '%s' "$endpoint" | tr '/?=.&' '_____')"
printf '%s\n' "$endpoint" >>"$GH_FIX/calls"
if [ -f "$GH_FIX/$key.err" ]; then cat "$GH_FIX/$key.err" >&2; exit 1; fi
if [ -f "$GH_FIX/$key.out" ]; then cat "$GH_FIX/$key.out"; exit 0; fi
echo "gh: Not Found (HTTP 404)" >&2
exit 1
STUB
chmod +x "$TMP/bin/gh"

R=heavy-duty/demo
fix() { # $1 = fixture dir, $2 = endpoint, $3 = payload
  local key
  key="$(printf '%s' "$2" | tr '/?=.&' '_____')"
  printf '%s' "$3" >"$1/$key.out"
}
fixerr() {
  local key
  key="$(printf '%s' "$2" | tr '/?=.&' '_____')"
  printf '%s\n' "$3" >"$1/$key.err"
}
scenario() { # $1 = name, $2 = labels JSON array → a fixture dir with PR 7 and its merge base
  local d="$TMP/fix-$1"
  rm -rf "$d"
  mkdir -p "$d"
  fix "$d" "repos/$R/pulls/7" "{\"head\":{\"sha\":\"HEAD1\"},\"base\":{\"sha\":\"TIP1\"},\"labels\":$2}"
  fix "$d" "repos/$R/compare/TIP1...HEAD1" '{"merge_base_commit":{"sha":"MB1"}}'
  printf '%s\n' "$d"
}
version() { # $1 = dir, $2 = path, $3 = sha, $4 = file bytes → the contents API's JSON for that file
  # A file at the merge base is also on the base branch's tip unless a row
  # writes the tip itself (after this call, which then overrides it).
  local json
  json="$(jq -n --arg c "$(printf '%s' "$4" | base64 -w0)" '{type: "file", encoding: "base64", content: $c}')"
  fix "$1" "repos/$R/contents/$2?ref=$3" "$json"
  if [ "$3" = MB1 ]; then fix "$1" "repos/$R/contents/$2?ref=TIP1" "$json"; fi
}

guard() { # $1 = fixture dir, rest = args
  local d="$1"
  shift
  env PATH="$TMP/bin:$PATH" GH_FIX="$d" LABELS_CONF="$TMP/labels.conf" bash "$CMD" "$@"
}

conf
d="$(scenario plain '[]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
version "$d" VERSION HEAD1 $'0.8.0-dev\n'
check "an ordinary PR passes" 0 "release-label: success: no release" guard "$d" --repo "$R" --pr 7

d="$(scenario unlabelled '[{"name":"enhancement"}]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
version "$d" VERSION HEAD1 $'0.8.0\n'
check "a release PR without the label fails (exit 1)" 1 "release-label: failure" guard "$d" --repo "$R" --pr 7
check "--format json is the check run's body" 1 '"name": "release-label"' \
  guard "$d" --repo "$R" --pr 7 --format json
json_field() { guard "$d" --repo "$R" --pr 7 --format json | jq -r "$1"; }
check "...posted on the PR's head" 0 "HEAD1" json_field .head_sha
check "...completed" 0 "completed" json_field .status
check "...with the failure conclusion" 0 "failure" json_field .conclusion
check "...a title" 0 "release without the release label" json_field .output.title
check "...and the summary naming the transition" 0 "VERSION 0.8.0-dev → 0.8.0" json_field .output.summary
# external_id carries the `release` state the verdict was judged on, from the
# same read as head_sha: a driver merging on the verdict compares against it.
check "...and external_id the release state judged: absent here" 0 "release=no" json_field .external_id

d="$(scenario labelled '[{"name":"release"}]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
version "$d" VERSION HEAD1 $'0.8.0\n'
check "a labelled release PR passes" 0 "success: release, labelled" guard "$d" --repo "$R" --pr 7
json_ok() { guard "$d" --repo "$R" --pr 7 --format json | jq -r .conclusion; }
check "...with the success conclusion" 0 "success" json_ok
json_ext() { guard "$d" --repo "$R" --pr 7 --format json | jq -r .external_id; }
check "...judged with the label: external_id release=yes" 0 "release=yes" json_ext

# The merge base, not the base branch's tip: main moved to a new release and
# re-armed, and a branch cut before that never touched VERSION.
d="$(scenario stale-branch '[]')"
version "$d" VERSION MB1 $'0.8.0\n'
version "$d" VERSION TIP1 $'0.8.1-dev\n'
version "$d" VERSION HEAD1 $'0.8.0\n'
check "the version is compared with the merge base, not the base tip" 0 "success: no release" \
  guard "$d" --repo "$R" --pr 7

d="$(scenario whitespace '[]')"
version "$d" VERSION MB1 $' 0.8.0-dev \n\n'
version "$d" VERSION HEAD1 $'0.8.0-dev'
check "whitespace never makes a version differ" 0 "success: no release" guard "$d" --repo "$R" --pr 7

d="$(scenario new-file '[]')"
version "$d" VERSION HEAD1 $'1.0.0\n'
check "a version file new on the PR at a bare version fails unlabelled" 1 "VERSION (new) → 1.0.0" \
  guard "$d" --repo "$R" --pr 7

d="$(scenario missing '[]')"
check "no version file on either side is a configuration error: red, never a pass" 1 "name the right file with version_file=" \
  guard "$d" --repo "$R" --pr 7
cfg_json() { guard "$d" --repo "$R" --pr 7 --format json 2>/dev/null | jq -r "$1"; }
check "...posted as a failing check run" 0 "failure" cfg_json .conclusion
check "...titled no verdict" 0 "no verdict: configuration error" cfg_json .output.title
check "...with the fault in its summary" 0 "VERSION exists neither on the base branch at TIP1 nor at the head of #7" cfg_json .output.summary
check "...on the PR's head" 0 "HEAD1" cfg_json .head_sha

# A track a later merge added to main and to version_file= is on the base
# branch's tip but at neither end of an older PR: that PR does not reach it.
conf "version_file=VERSION apps/new/VERSION"
d="$(scenario older-pr '[]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
version "$d" VERSION HEAD1 $'0.8.0-dev\n'
version "$d" apps/new/VERSION TIP1 $'1.0.0-dev\n'
check "a track added on main after the PR branched is not this PR's to release" 0 "success: no release" \
  guard "$d" --repo "$R" --pr 7
version "$d" VERSION HEAD1 $'0.8.0\n'
check "...while the tracks it does reach are still guarded" 1 "VERSION 0.8.0-dev → 0.8.0" \
  guard "$d" --repo "$R" --pr 7
conf

# Only a PATH not found is an absent file. A ref GitHub cannot resolve yet —
# a replica behind a fresh push — is a 404 too, and must never read as a
# deleted version file (a false green) or a missing base (a false red).
d="$(scenario lagging-head '[]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
fixerr "$d" "repos/$R/contents/VERSION?ref=HEAD1" "gh: No commit found for the ref HEAD1 (HTTP 404)"
check "a 404 for an unresolvable head ref is no verdict, not a deleted file" 2 "No commit found for the ref HEAD1" \
  guard "$d" --repo "$R" --pr 7
d="$(scenario lagging-base '[]')"
version "$d" VERSION HEAD1 $'0.8.0-dev\n'
fixerr "$d" "repos/$R/contents/VERSION?ref=TIP1" "gh: No commit found for the ref TIP1 (HTTP 404)"
check "...nor, at the base, a missing file" 2 "No commit found for the ref TIP1" \
  guard "$d" --repo "$R" --pr 7

d="$(scenario directory '[]')"
fix "$d" "repos/$R/contents/VERSION?ref=TIP1" '[{"name":"x","type":"file"}]'
fix "$d" "repos/$R/contents/VERSION?ref=MB1" '[{"name":"x","type":"file"}]'
fix "$d" "repos/$R/contents/VERSION?ref=HEAD1" '[{"name":"x","type":"file"}]'
check "a version_file= naming a directory is a configuration error" 1 "VERSION at TIP1 is a directory, not a version file" \
  guard "$d" --repo "$R" --pr 7
fix "$d" "repos/$R/contents/VERSION?ref=TIP1" '{"type":"symlink","target":"x"}'
check "...and so is one naming a symlink" 1 "is a symlink, not a version file" guard "$d" --repo "$R" --pr 7

d="$(scenario unreadable '[]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
fixerr "$d" "repos/$R/contents/VERSION?ref=HEAD1" "gh: Server Error (HTTP 502)"
check "a failed read that is not a 404 is no verdict" 2 "cannot read VERSION at HEAD1: gh: Server Error (HTTP 502)" \
  guard "$d" --repo "$R" --pr 7
stdout_empty() { [ -z "$(guard "$d" --repo "$R" --pr 7 --format json 2>/dev/null)" ]; }
check "...a transient one, so it prints no check run on stdout" 0 "" stdout_empty

d="$(scenario pr-unreadable '[]')"
rm -f "$d"/repos_*pulls_7.out
fixerr "$d" "repos/$R/pulls/7" "gh: Bad credentials (HTTP 401)"
check "an unreadable pull request is no verdict" 2 "cannot read pull request #7" guard "$d" --repo "$R" --pr 7

d="$(scenario pipe '[]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
version "$d" VERSION HEAD1 $'0.8.0|x\n'
check "a version holding the decision's separator is a configuration error" 1 "holds a '|'" guard "$d" --repo "$R" --pr 7

conf "version_file=package.json"
d="$(scenario pkg '[]')"
version "$d" package.json MB1 '{"name":"x","version":"2.0.0-dev","dependencies":{"y":"1.0.0"}}'
version "$d" package.json HEAD1 '{"name":"x","version":"2.0.0","dependencies":{"y":"1.0.0"}}'
check "package.json is read through its version field" 1 "package.json 2.0.0-dev → 2.0.0" \
  guard "$d" --repo "$R" --pr 7
version "$d" package.json HEAD1 '{"name":"x","dependencies":{"version":"9.9.9"}}'
check "a package.json with no version field is a configuration error" 1 "has no version field" \
  guard "$d" --repo "$R" --pr 7
version "$d" package.json MB1 '{"version":"2.0.0-dev","scripts":{"t":"a || b | c"}}'
version "$d" package.json HEAD1 '{"version":"2.0.0-dev","scripts":{"t":"a || b | c"}}'
check "a package.json with piped scripts is guarded, not refused" 0 "success: no release" \
  guard "$d" --repo "$R" --pr 7
version "$d" package.json HEAD1 '{"version":"2.0.0","scripts":{"t":"a || b | c"}}'
check "...and its release still needs the label" 1 "package.json 2.0.0-dev → 2.0.0" \
  guard "$d" --repo "$R" --pr 7

conf "version_file=VERSION apps/admin/VERSION"
d="$(scenario tracks '[]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
version "$d" VERSION HEAD1 $'0.8.0-dev\n'
version "$d" apps/admin/VERSION MB1 $'2.0.0-dev\n'
version "$d" apps/admin/VERSION HEAD1 $'2.0.0\n'
check "every release track's version file is guarded" 1 "apps/admin/VERSION 2.0.0-dev → 2.0.0" \
  guard "$d" --repo "$R" --pr 7

conf "version_file=VERSION apps/admn/VERSION"
check "a mistyped track path is a configuration error, not an unguarded track" 1 "apps/admn/VERSION exists neither on the base branch" \
  guard "$d" --repo "$R" --pr 7
conf "version_file=../VERSION"
check "a malformed version_file= is a configuration error" 1 "malformed version_file path" guard "$d" --repo "$R" --pr 7
cfg_title() { guard "$d" --repo "$R" --pr 7 --format json 2>/dev/null | jq -r .output.title; }
check "...titled no verdict" 0 "no verdict: configuration error" cfg_title
missing_conf() { env PATH="$TMP/bin:$PATH" GH_FIX="$d" LABELS_CONF="$TMP/absent.conf" bash "$CMD" --repo "$R" --pr 7; }
check "a missing labels.conf is a configuration error" 1 "absent.conf is missing" missing_conf
conf
check "--repo is required" 2 "--repo must be" guard "$d" --pr 7
check "--pr must be a number" 2 "--pr must be a pull request number" guard "$d" --repo "$R" --pr 7a
check "--format is a closed set" 2 "--format must be text or json" guard "$d" --repo "$R" --pr 7 --format yaml
check "an unknown argument is refused" 2 "unknown argument" guard "$d" --repo "$R" --pr 7 --merge

# --- the composite action -----------------------------------------------------

d="$(scenario action '[]')"
version "$d" VERSION MB1 $'0.8.0-dev\n'
version "$d" VERSION HEAD1 $'0.8.0\n'
fix "$d" "repos/$R/contents/.github/labels.conf?ref=main" $'panel=a\ntriage-actors=t\n'
action() {
  env PATH="$TMP/bin:$PATH" GH_FIX="$d" GITHUB_REPOSITORY="$R" PR_NUMBER="${1-7}" BASE_REF="${2-main}" \
    GITHUB_ACTION_PATH="$ROOT/actions/release-label" bash "$ROOT/actions/release-label/run.sh"
}
check "the action reads labels.conf from the base branch and runs the guard" 1 "release-label: failure" action
check "the action without a PR number is no verdict" 2 "pull request number is unavailable" action ""
check "the action with an unreadable labels.conf is no verdict" 2 "cannot read .github/labels.conf on dev" action 7 dev
check "action.yml runs run.sh with the PR's number and base branch" 0 'bash "$GITHUB_ACTION_PATH/run.sh"' \
  cat "$ROOT/actions/release-label/action.yml"
check "...passing the base ref" 0 "BASE_REF: \${{ github.event.pull_request.base.ref }}" \
  cat "$ROOT/actions/release-label/action.yml"
check "the action checks out nothing" 1 "" grep -q "actions/checkout" "$ROOT/actions/release-label/action.yml"

# --- the housekeeping job -----------------------------------------------------

job() { # $1 = file → the release-label job's own block
  awk '/^  release-label:$/ { f = 1; print; next } f && /^  [a-z]/ { exit } f && /^```/ { exit } f' "$1"
}
GUIDE="$ROOT/docs/CONSUMERS.md"
SELF="$ROOT/.github/workflows/self-housekeeping.yml"
job "$GUIDE" >"$TMP/stub-job"
job "$SELF" >"$TMP/self-job"
check "the guide's housekeeping stub carries the release-label job" 0 "uses: heavy-duty/ceremony/actions/release-label@<pinned-tag>" \
  cat "$TMP/stub-job"
check "...on every PR event, edited included, so a skip never stands in for a verdict" 0 \
  "    if: github.event_name == 'pull_request_target'" grep -x "    if: github.event_name == 'pull_request_target'" "$TMP/stub-job"
check "...granting reads only" 0 "pull-requests: read" cat "$TMP/stub-job"
check_absent "...and no write" 0 "write" cat "$TMP/stub-job"
check "the dogfood runs the local action" 0 "uses: ./actions/release-label" cat "$TMP/self-job"
check "the sweep grades the release guard by default" 0 "default: refs-not-closing release-label" \
  grep -F "default: refs-not-closing release-label" "$ROOT/.github/workflows/labels-sweep.yml"

# --- labels.conf settings never read as label rows ----------------------------

conf "version_file=VERSION" "maintainer=m" "maintainer_merge=squash" "maintainer_merge_release=off" "driver=actions" "planning=crew" "auto_merge=off" "auto_merge_release=off" \
  "scope:x|C5DEF5|An x"
reconcile_load() {
  bash -c '. "$1"; load_config "$2" && configured_label_rows "$2"' _ \
    "$ROOT/actions/labels-reconcile/labels-reconcile.sh" "$TMP/labels.conf"
}
check "labels-reconcile loads a conf carrying every setting" 0 "scope:x|C5DEF5|An x" reconcile_load
check_absent "...and creates no label named after one" 0 "version_file" reconcile_load
conf "versionfile=VERSION"
check "a misspelt setting is still a malformed label row" 1 "malformed label row: versionfile=VERSION" reconcile_load

printf '\nrelease-label: %d passed, %d failed\n' "$PASS" "$FAIL"
[ "$FAIL" -eq 0 ]
