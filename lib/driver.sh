#!/usr/bin/env bash
# lib/driver.sh — who runs this repository's bookkeeping, and whether ceremony
# plans it (#652).
#
# Two settings in .github/labels.conf, both optional:
#
#   driver=crew | driver=actions     — the one sweeper. No line means actions.
#   planning=crew | planning=ceremony — who holds the plan. No line means
#                                      ceremony; crew turns the epic sweep off.
#   auto_merge= / auto_merge_release= — off | merge | squash | rebase, read
#                                      by ceremony-maintain. No line means off.
#
# EXACTLY ONE DRIVER SWEEPS A REPOSITORY, because the reconciler assumes it
# never races itself ("request the human once"). So the Actions sweep asks
# this file before it does anything, and ceremony-maintain asks it before it
# does anything, and each stands down when the repository names the other.
# There is no automatic fallback and no heartbeat: when crew's engine is down
# a human dispatches the sweep by hand from the Actions tab, which is the one
# Actions run a driver=crew repository still honours, or sets driver=actions.
#
# Sourced for its functions (the workflows' gate, ceremony-maintain, the
# tests); executed as `driver.sh gate` from a workflow step.

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  set -euo pipefail
else
  set -u
fi

# conf_one_setting FILE KEY DEFAULT ALLOWED... → the value, or rc 2 naming why.
# A setting written twice, or with a value outside its closed set, is refused
# rather than read: a typo in `driver=` that silently meant `actions` would put
# two sweepers on one board, which is the exact race this setting prevents.
conf_one_setting() {
  local conf="$1" key="$2" default="$3" line value="" seen=false allowed
  shift 3
  [ -f "$conf" ] || {
    echo "driver: missing config: $conf" >&2
    return 2
  }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*)
        [ "$seen" = false ] || {
          echo "driver: duplicate $key= line in $conf" >&2
          return 2
        }
        seen=true
        value="${line#"$key="}"
        ;;
    esac
  done <"$conf"
  [ "$seen" = true ] || {
    printf '%s\n' "$default"
    return 0
  }
  for allowed in "$@"; do
    if [ "$value" = "$allowed" ]; then
      printf '%s\n' "$value"
      return 0
    fi
  done
  echo "driver: $key=$value in $conf is not one of: $*" >&2
  return 2
}

conf_driver() { # $1 = labels.conf → crew | actions (no line: actions)
  conf_one_setting "$1" driver actions crew actions
}

conf_planning() { # $1 = labels.conf → crew | ceremony (no line: ceremony)
  conf_one_setting "$1" planning ceremony crew ceremony
}

# The merge policy where crew's engine presses merge (#652). Ceremony states
# the policy and the engine presses: these are the sweep's auto_merge and
# auto_merge_release inputs, moved into the repository's own conf so a
# repository on the driver=crew caller keeps them. Same closed set, same
# default: off, the human merges.
conf_auto_merge() { # $1 = labels.conf → off | merge | squash | rebase
  conf_one_setting "$1" auto_merge off off merge squash rebase
}

conf_auto_merge_release() { # $1 = labels.conf → off | merge | squash | rebase
  conf_one_setting "$1" auto_merge_release off off merge squash rebase
}

# driver_gate ROLE DRIVER EVENT ACTOR → yes | no — may this Actions job run?
#
#   sweep  — the labels sweep (labels-sweep.yml). Under driver=crew it runs on
#            a hand dispatch only: workflow_dispatch by a person. A dispatch by
#            a bot is the old labels caller's trigger job waking it, and a
#            schedule is the cron of a caller not yet rewritten — both are an
#            automatic second sweeper, so both stand down.
#   rerun  — the rerun service (ci-rerun.yml). Under driver=crew the engine
#            services rerun asks, so this never runs.
#
# Under driver=actions every role runs, exactly as before #652.
driver_gate() {
  local role="$1" driver="$2" event="$3" actor="$4"
  [ "$driver" = crew ] || {
    echo yes
    return 0
  }
  case "$role" in
    sweep)
      if [ "$event" = workflow_dispatch ]; then
        case "$actor" in
          "" | *"[bot]") echo no ;;
          *) echo yes ;;
        esac
      else
        echo no
      fi
      ;;
    rerun) echo no ;;
    *)
      echo "driver: unknown gate role '$role'" >&2
      return 2
      ;;
  esac
}

# `driver.sh gate ROLE` — the workflow step. Reads LABELS_CONF (default
# .github/labels.conf, the default branch's, which the job already checked
# out), GITHUB_EVENT_NAME and GITHUB_ACTOR, and writes run=yes|no to
# GITHUB_OUTPUT. A malformed setting fails the step: red is the alarm.
gate_main() {
  local role="${1:-}" conf driver verdict
  [ -n "$role" ] || {
    echo "usage: driver.sh gate sweep|rerun" >&2
    return 2
  }
  conf="${LABELS_CONF:-.github/labels.conf}"
  driver="$(conf_driver "$conf")" || return 2
  verdict="$(driver_gate "$role" "$driver" "${GITHUB_EVENT_NAME:-}" "${GITHUB_ACTOR:-}")" || return 2
  if [ "$verdict" = yes ]; then
    echo "driver: driver=$driver — the $role job runs (${GITHUB_EVENT_NAME:-no event} by ${GITHUB_ACTOR:-nobody})"
  else
    echo "driver: driver=$driver — the $role job stands down: crew's engine sweeps this repository (${GITHUB_EVENT_NAME:-no event} by ${GITHUB_ACTOR:-nobody}). Dispatch it by hand, or set driver=actions, to sweep from Actions."
  fi
  if [ -n "${GITHUB_OUTPUT:-}" ]; then
    printf 'run=%s\n' "$verdict" >>"$GITHUB_OUTPUT"
  fi
}

if [ "${BASH_SOURCE[0]}" = "$0" ]; then
  case "${1:-}" in
    gate) shift; gate_main "$@" ;;
    *) echo "usage: driver.sh gate sweep|rerun" >&2; exit 2 ;;
  esac
fi
