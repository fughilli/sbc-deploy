#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034,SC2163  # sources the script under test; its globals are set here
# End-to-end test of `update` / `deploy_live` capability handling against a FAKE
# board: ssh and nix are shell functions that answer from a scratch dir, so this
# runs the real cmd_update/cmd_deploy control flow with no network and no Nix.
# The fake flake mimics a consumer: its "closure" records SBC_AP_DONGLE /
# SBC_SERIALIZE_FLASH from the environment the way the consumer's nix would.
set -euo pipefail

script="${1:?usage: update_flow_test.sh <path to sbc_deploy.sh>}"
export HOME="${HOME:-${TEST_TMPDIR:-/tmp}}"  # bazel test leaves HOME unset; the script reads it
SBC_DEPLOY_SOURCE_ONLY=1 source "$script" test
set +e

T="$(mktemp -d)"; trap 'rm -rf "$T"' EXIT
fails=0
check() {
  if [[ "$2" == "$3" ]]; then echo "PASS $1"
  else echo "FAIL $1"; echo "  expected: $(printf '%q' "$2")"; echo "  actual:   $(printf '%q' "$3")"; fails=$((fails + 1)); fi
}

# ---- fakes -----------------------------------------------------------------
key_paths() { PRIV="$T/key"; PUB="$T/key.pub"; : > "$PRIV"; : > "$PUB"; }
flake_build_dir() { echo "$T/flake"; }
prepare_backend() { :; }
maybe_push_cache() { :; }
gc_root_link() { echo "$T/gcroot"; }
remote_hw_probe() { HW_FAMILY=raspberrypi; HW_MODEL="Raspberry Pi 3 Model B Plus Rev 1.3"; }
board_dir="$T/board"   # the fake board's filesystem
nix() {
  case "$1" in
    build)  # a "closure" whose record reflects the eval environment
      local top="$T/store/system-$RANDOM"
      mkdir -p "$top/etc/sbc"
      printf 'SBC_AP_DONGLE=%s\nSBC_SERIALIZE_FLASH=%s\n' \
        "$([[ "${SBC_AP_DONGLE:-}" == 1 ]] && echo 1 || echo 0)" \
        "$([[ "${SBC_SERIALIZE_FLASH:-}" == 1 ]] && echo 1 || echo 0)" > "$top/etc/sbc/build-profile"
      echo "$top" ;;
    copy) echo "copy $*" >> "$T/copied" ;;
  esac
}
ssh() {
  local cmd="${*: -1}"
  case "$cmd" in
    "cat /etc/sbc/build-profile 2>/dev/null")
      cat "$board_dir/current/etc/sbc/build-profile" 2>/dev/null ;;
    "cat /var/lib/sbc/profile 2>/dev/null") cat "$board_dir/profile" 2>/dev/null ;;
    "cat /var/lib/sbc/hostname 2>/dev/null") echo hitl-rig-3 ;;
    "readlink -f /run/current-system") readlink -f "$board_dir/current" ;;
    PROBE) cat "$board_dir/probe" 2>/dev/null ;;
    nix-env*) local top="${cmd#*--set \'}"; top="${top%%\'*}"; ln -sfn "$top" "$board_dir/current"; echo switched >> "$T/switched" ;;
    *"cat > /var/lib/sbc/profile.tmp"*) cat > "$board_dir/profile" ;;
    *) echo "unexpected ssh: $cmd" >&2; return 1 ;;
  esac
}

reset_board() {  # reset_board <profile> <probe output> [<running record>]
  rm -rf "$board_dir" "$T/copied" "$T/switched"; mkdir -p "$board_dir/legacy"
  printf '%s' "$1" > "$board_dir/profile"
  printf '%s' "$2" > "$board_dir/probe"
  if [[ -n "${3:-}" ]]; then mkdir -p "$board_dir/legacy/etc/sbc"; printf '%s\n' "$3" > "$board_dir/legacy/etc/sbc/build-profile"; fi
  ln -sfn "$board_dir/legacy" "$board_dir/current"
  RUNNING_CAPS=""; RUNNING_CAPS_SRC=""
}
run() {  # run <subcmd> [ENV=VAL ...] — fresh subshell, like a fresh bazel run
  local sub="$1"; shift
  ( for kv in "$@"; do export "$kv"; done
    OPERATOR_SBC_KEYS=" $(compgen -e | grep '^SBC_' | tr '\n' ' ')"
    export SBC_RUNNING_CAPS_CMD=PROBE SBC_BOARD=raspberry-pi-3 SBC_BOARD_PINNED=1
    FLAKE_SUBDIR=x NIXOS_ATTR=hitl-rig POSITIONAL=(board)
    "cmd_$sub" ) > "$T/out" 2>&1
}
switched() { [[ -s "$T/switched" ]] && echo yes || echo no; }

# 1. hitl-rig-3 today: profile has only SBC_ANALYZER=0, the running (legacy)
#    system shows the dongle AP + serialized flash. update must keep both.
reset_board 'SBC_ANALYZER=0' $'SBC_AP_DONGLE=1\nSBC_SERIALIZE_FLASH=1'
run update; rc=$?
check rig3-update-rc 0 "$rc"
check rig3-update-switched yes "$(switched)"
check rig3-new-record "SBC_AP_DONGLE=1
SBC_SERIALIZE_FLASH=1" "$(cat "$board_dir/current/etc/sbc/build-profile")"
check rig3-profile-recorded "SBC_ANALYZER=0
SBC_AP_DONGLE=1
SBC_SERIALIZE_FLASH=1" "$(cat "$board_dir/profile")"
grep -q "WARNING: capability SBC_AP_DONGLE=1 is NOT in" "$T/out"; check rig3-loud-warning 0 $?

# 2. The next plain update reads the running record (no probe needed) and is quiet.
run update; rc=$?
check rig3-second-update-rc 0 "$rc"
grep -q "WARNING" "$T/out"; check rig3-second-update-quiet 1 $?
check rig3-second-record "SBC_AP_DONGLE=1
SBC_SERIALIZE_FLASH=1" "$(cat "$board_dir/current/etc/sbc/build-profile")"

# 3. A raw deploy_live without the flags would drop them -> refused pre-switch,
#    nothing copied.
reset_board 'SBC_ANALYZER=0' '' $'SBC_AP_DONGLE=1\nSBC_SERIALIZE_FLASH=1'
run deploy; rc=$?
check deploy-live-refused 1 "$rc"
check deploy-live-not-switched no "$(switched)"
check deploy-live-not-copied no "$([[ -s "$T/copied" ]] && echo yes || echo no)"
grep -q "REFUSING to switch" "$T/out"; check deploy-live-refusal-msg 0 $?

# 4. ... and goes through when the operator exports them.
run deploy SBC_AP_DONGLE=1 SBC_SERIALIZE_FLASH=1; rc=$?
check deploy-live-explicit-rc 0 "$rc"

# 5. Deliberate change via an explicit export: allowed, and recorded.
reset_board 'SBC_AP_DONGLE=1' '' $'SBC_AP_DONGLE=1\nSBC_SERIALIZE_FLASH=1'
run update SBC_AP_DONGLE=0; rc=$?
check explicit-change-rc 0 "$rc"
check explicit-change-recorded "SBC_AP_DONGLE=0
SBC_SERIALIZE_FLASH=1" "$(cat "$board_dir/profile")"

# 6. Committed profile and running system disagree -> update refuses.
reset_board 'SBC_AP_DONGLE=0' '' $'SBC_AP_DONGLE=1\nSBC_SERIALIZE_FLASH=0'
run update; rc=$?
check conflict-refused 1 "$rc"
check conflict-not-switched no "$(switched)"

# 7. A board with no record and no probe output keeps the old behaviour.
reset_board 'SBC_AP_DONGLE=1' ''
run update; rc=$?
check legacy-noprobe-rc 0 "$rc"
check legacy-noprobe-record "SBC_AP_DONGLE=1
SBC_SERIALIZE_FLASH=0" "$(cat "$board_dir/current/etc/sbc/build-profile")"

if (( fails )); then echo "--- last output:"; cat "$T/out"; echo "$fails test(s) failed"; exit 1; fi
echo "all update-flow tests passed"
