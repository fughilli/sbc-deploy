#!/usr/bin/env bash
# shellcheck disable=SC1090,SC2034  # sources the script under test; its globals are set here
# Which deploy key a board gets: its own (deploy_key.<host>) when there is one.
set -euo pipefail

script="${1:?usage: host_key_test.sh <path to sbc_deploy.sh>}"
export HOME="${HOME:-${TEST_TMPDIR:-/tmp}}"
SBC_DEPLOY_SOURCE_ONLY=1 source "$script" test
set +e

D="$(mktemp -d)"; trap 'rm -rf "$D"' EXIT
SECRETS_DIR_OVERRIDE="$D"
touch "$D"/deploy_key{,.pub} "$D"/deploy_key.rig-a{,.pub} "$D"/deploy_key.rig-c

fails=0
check() {  # check <name> <expected> <actual>
  if [[ "$2" == "$3" ]]; then echo "PASS $1"; else echo "FAIL $1: wanted $2, got $3"; fails=$((fails + 1)); fi
}
paths() { key_paths "$@" 2>/dev/null; echo "${PRIV#"$D"/} ${PUB#"$D"/}"; }

check own "deploy_key.rig-a deploy_key.rig-a.pub" "$(paths rig-a)"
check own-with-domain "deploy_key.rig-a deploy_key.rig-a.pub" "$(paths rig-a.local)"
check other-host "deploy_key deploy_key.pub" "$(paths rig-b)"
check similar-name "deploy_key deploy_key.pub" "$(paths rig-ab)"
check no-host "deploy_key deploy_key.pub" "$(paths)"
check empty-host "deploy_key deploy_key.pub" "$(paths "")"
(key_paths rig-c) >/dev/null 2>&1; check no-public-half 1 "$?"

# Every command that logs in to a board picks the board's key.
log="$D/log"
ssh() { echo "$*" >>"$log"; }
exec() { "$@"; }
POSITIONAL=(rig-a) DEPLOY_USER=root PROJECT=p NIXOS_ATTR="" HOSTNAME_ATTR=""
(cmd_ssh) >/dev/null 2>&1
check ssh-uses-it 1 "$(grep -c -- "-i $D/deploy_key.rig-a " "$log")"
: >"$log"; echo k >"$D/tailscale-authkey"
(cmd_seed_tailscale) >/dev/null 2>&1
check seed-uses-it 0 "$(grep -vc -- "-i $D/deploy_key.rig-a " "$log")"
check seed-ran yes "$([[ -s "$log" ]] && echo yes)"

exit "$fails"
