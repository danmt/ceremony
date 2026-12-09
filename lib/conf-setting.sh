#!/usr/bin/env bash
# lib/conf-setting.sh — read one key=value setting from .github/labels.conf
# (#652). Sourced, never executed. Which lines are settings is
# lib/settings.sh's; this reads the value of one.

conf_setting() { # $1 = conf, $2 = key → its value, empty when absent; a duplicate is refused
  # A duplicate is refused rather than resolved first-wins or last-wins: two
  # lines for one setting are a conf someone half-edited, and which half they
  # meant is not this reader's to guess.
  local conf="$1" key="$2" line value="" seen=false
  [ -f "$conf" ] || {
    echo "settings: missing config: $conf" >&2
    return 1
  }
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      "$key="*)
        [ "$seen" = false ] || {
          echo "settings: duplicate $key= line in $conf" >&2
          return 1
        }
        seen=true
        value="${line#"$key="}"
        ;;
    esac
  done <"$conf"
  printf '%s\n' "$value"
}
