#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034,SC2163  # sources the script under test; its globals are set here
# Unit tests for the build-profile round trip in sbc_deploy.sh (profile parsing,
# update's restore plan, the pre-switch guard, and the post-switch merge). Pure
# functions only: the script is sourced with SBC_DEPLOY_SOURCE_ONLY=1, no ssh/nix.
set -euo pipefail

script="${1:?usage: build_profile_test.sh <path to sbc_deploy.sh>}"
export HOME="${HOME:-${TEST_TMPDIR:-/tmp}}"  # bazel test leaves HOME unset; the script reads it
SBC_DEPLOY_SOURCE_ONLY=1 source "$script" test
set +e

fails=0
check() {  # check <name> <expected> <actual>
  if [[ "$2" == "$3" ]]; then echo "PASS $1"
  else
    echo "FAIL $1"; echo "  expected: $(printf '%q' "$2")"; echo "  actual:   $(printf '%q' "$3")"
    fails=$((fails + 1))
  fi
}

# --- profile_normalize / profile_get / profile_keys ---
check normalize "SBC_A=1
SBC_B=x y" "$(profile_normalize $'# comment\r\n  SBC_A=0\r\nnot a line\nSBC_B=x y  \nSBC_A=1\nFOO=1')"
check get-present "1" "$(profile_get $'SBC_A=1\nSBC_B=0' SBC_A)"
profile_get $'SBC_A=1' SBC_AB >/dev/null; check get-absent-prefix "1" "$?"
check get-empty-value "" "$(profile_get $'SBC_A=' SBC_A)"
profile_get $'SBC_A=' SBC_A >/dev/null; check get-empty-value-present "0" "$?"
check keys "SBC_A
SBC_B" "$(profile_keys $'SBC_A=1\nSBC_B=0\nSBC_A=2')"

# --- profile_merge (post-switch commit) ---
# The hitl-rig-3 case: a hand-written profile with only a vestigial flag; the
# record adds the real ones, the vestigial line is kept.
check merge-appends "SBC_ANALYZER=0
SBC_AP_DONGLE=1
SBC_SERIALIZE_FLASH=1" "$(profile_merge 'SBC_ANALYZER=0' $'SBC_AP_DONGLE=1\nSBC_SERIALIZE_FLASH=1')"
check merge-replaces-in-place "SBC_A=1
SBC_B=9" "$(profile_merge $'SBC_A=0\nSBC_B=9' 'SBC_A=1')"
check merge-empty-base "SBC_A=1" "$(profile_merge '' 'SBC_A=1')"

# --- plan_caps (update's restore) ---
OPERATOR_SBC_KEYS=" "
# rig-3 regression: committed profile lacks the dongle flags, the running system
# (inferred) has them -> adopt them instead of silently dropping them.
check plan-adopts-inferred "SET SBC_ANALYZER 0 committed
SET SBC_AP_DONGLE 1 probe
SET SBC_SERIALIZE_FLASH 1 probe" \
  "$(plan_caps 'SBC_ANALYZER=0' $'SBC_AP_DONGLE=1\nSBC_SERIALIZE_FLASH=1' probe)"
check plan-adopts-record "SET SBC_AP_DONGLE 1 record" "$(plan_caps '' 'SBC_AP_DONGLE=1' record)"
check plan-agree "SET SBC_AP_DONGLE 1 committed" "$(plan_caps 'SBC_AP_DONGLE=1' 'SBC_AP_DONGLE=1' record)"
check plan-conflict "CONFLICT SBC_AP_DONGLE 0 1" "$(plan_caps 'SBC_AP_DONGLE=0' 'SBC_AP_DONGLE=1' record)"
check plan-no-running "SET SBC_ANALYZER 1 committed" "$(plan_caps 'SBC_ANALYZER=1' '' none)"
# An explicit operator export always wins (and resolves a conflict).
OPERATOR_SBC_KEYS=" SBC_AP_DONGLE " SBC_AP_DONGLE=0
check plan-operator-wins "OVERRIDE SBC_AP_DONGLE 0 1" "$(plan_caps 'SBC_AP_DONGLE=0' 'SBC_AP_DONGLE=1' record)"
unset SBC_AP_DONGLE; OPERATOR_SBC_KEYS=" "

# --- diff_build_profiles (pre-switch guard) ---
check guard-same "" "$(diff_build_profiles $'SBC_AP_DONGLE=1\nSBC_AP_PMF=0' $'SBC_AP_PMF=0\nSBC_AP_DONGLE=1')"
# A plain deploy that lost the dongle flag must be blocked ...
check guard-blocks "BLOCK SBC_AP_DONGLE 1 0" "$(diff_build_profiles 'SBC_AP_DONGLE=1' 'SBC_AP_DONGLE=0')"
# ... unless the operator exported it.
OPERATOR_SBC_KEYS=" SBC_AP_DONGLE "
check guard-operator-change "CHANGE SBC_AP_DONGLE 1 0" "$(diff_build_profiles 'SBC_AP_DONGLE=1' 'SBC_AP_DONGLE=0')"
OPERATOR_SBC_KEYS=" "
# Keys only one side knows never block (a consumer adding or retiring a flag).
check guard-new-key "" "$(diff_build_profiles 'SBC_AP_DONGLE=1' $'SBC_AP_DONGLE=1\nSBC_NEW=0')"
check guard-retired-key "" "$(diff_build_profiles $'SBC_OLD=1\nSBC_AP_DONGLE=1' 'SBC_AP_DONGLE=1')"

# --- check_build_profile_change (dies on BLOCK, honours the escape hatch) ---
DEPLOY_HOST=board
RUNNING_CAPS='SBC_AP_DONGLE=1'; RUNNING_CAPS_SRC=probe
( check_build_profile_change /nix/store/x 'SBC_AP_DONGLE=0' ) >/dev/null 2>&1
check guard-dies "1" "$?"
( check_build_profile_change /nix/store/x 'SBC_AP_DONGLE=1' ) >/dev/null 2>&1
check guard-passes "0" "$?"
( SBC_SKIP_PROFILE_CHECK=1 check_build_profile_change /nix/store/x 'SBC_AP_DONGLE=0' ) >/dev/null 2>&1
check guard-skip "0" "$?"
( check_build_profile_change /nix/store/x '' ) >/dev/null 2>&1
check guard-no-new-record "0" "$?"
RUNNING_CAPS=''; RUNNING_CAPS_SRC=none
( check_build_profile_change /nix/store/x 'SBC_AP_DONGLE=0' ) >/dev/null 2>&1
check guard-no-running "0" "$?"

if (( fails )); then echo "$fails test(s) failed"; exit 1; fi
echo "all build-profile tests passed"
