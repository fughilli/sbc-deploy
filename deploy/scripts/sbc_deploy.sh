#!/usr/bin/env bash
# sbc-deploy — unified entrypoint for building/flashing an SBC NixOS image,
# deploying it live, and managing the deploy SSH key.
#
# This one script backs all three Bazel targets created by the `sbc_deploy`
# macro (deploy/defs.bzl); the target bakes in the subcommand + project config
# via the sh_binary `args`, and the operator appends the rest after `--`:
#
#   bazel run //path:NAME.image_sd    -- [--device /dev/sdX] [--no-write] [--hostname <name>] [nix args]
#   bazel run //path:NAME.deploy_live -- <host-or-ip> [--hostname <name>] [--user root] [--tailscale-ssh] [nix args]
#     (--tailscale-ssh: authenticate by tailnet identity + the tailnet ssh ACL instead
#      of a baked deploy key; pass the board's MagicDNS name as <host-or-ip>.)
#   bazel run //path:NAME.keys        -- {init|ensure|rotate|path|pub}
#
# --hostname sets the board's IDENTITY (networking.hostName), and is meant to be
# given ONCE at commissioning (image_sd). It's then recorded on the board and
# reused automatically: deploy_live sources the identity from the board itself
# (/var/lib/sbc/hostname), so a redeploy never resets it. See cmd_deploy.
#
# Everything is anchored on the SOURCE tree via BUILD_WORKSPACE_DIRECTORY (set
# by `bazel run`), never on the read-only runfiles copy — the flake, the
# secrets dir and the generated key all live in the operator's checkout. This
# is what lets one generic script serve any consuming repo: the macro only has
# to tell it the project name and the workspace-relative flake dir.
#
# Requires `nix` (with flakes) on the host actually running a build or deploy.
# `keys` needs only ssh-keygen; `ssh`/`deploy` need `ssh`.
set -euo pipefail

# Runs under the nixpkgs-vendored bash via launch.sh (see deploy/defs.bzl).
# Set SBC_DEBUG=1 to confirm which interpreter is in use + resolved wifi config.
[[ -n "${SBC_DEBUG:-}" ]] && {
  echo "sbc-deploy: bash=${BASH:-?} ${BASH_VERSION:-?}" >&2
  echo "sbc-deploy: wifi_config_json=${SBC_WIFI_CONFIG_JSON:-<none>}" >&2
  echo "sbc-deploy: zstd=${SBC_ZSTD:-<none>}" >&2
  echo "sbc-deploy: pv=${SBC_PV:-<none>}" >&2
}

# --- config, overridable by flags or environment ---------------------------
SUBCMD="${1:-}"
[[ $# -gt 0 ]] && shift || true

PROJECT="${SBC_PROJECT:-sbc}"          # name; key comment + messages
FLAKE_SUBDIR="${SBC_FLAKE_SUBDIR:-}"   # path to the flake dir, relative to repo root
IMAGE_ATTR="${SBC_IMAGE_ATTR:-images.sdImage}"
# --hostname is the board IDENTITY (networking.hostName — and, under a consumer's
# naming scheme, the tailscale name + AP SSID). Set once at commissioning; it
# reaches the flake via $SBC_HOSTNAME_OVERRIDE. On deploy_live cmd_deploy sources
# the identity from the board instead (see there); empty => flake baked hostName.
HOSTNAME_ATTR="${SBC_HOSTNAME:-}"
# --nixos-attr is which nixosConfigurations.<attr> deploy/ssh build — the config
# variant, baked by the target (image mode uses --attr instead). NOT the identity.
NIXOS_ATTR="${SBC_NIXOS_ATTR:-}"
SECRETS_DIR_OVERRIDE="${SBC_DEPLOY_KEY_DIR:-}"
# Tailscale auth key file for the seed_tailscale target. Default: a
# `tailscale-authkey` file in the same gitignored secrets/ dir as the deploy key.
# Override with --authkey-file (absolute, or repo-root-relative).
TS_AUTHKEY_FILE="${SBC_TAILSCALE_AUTHKEY_FILE:-}"

DEVICE=""
WRITE=1
DEPLOY_USER="root"
# deploy_live over Tailscale SSH: authenticate by tailnet identity + ACL instead of a
# baked deploy key. No key generated/required, and ssh/nix-copy drop `-i <key>`.
TAILSCALE_SSH="${SBC_TAILSCALE_SSH:-0}"
DEPLOY_HOST=""
# Remote/VM aarch64-linux build machine(s). On aarch64-darwin (Apple Silicon)
# the host can't build the Linux image locally, so builds must be dispatched to
# a native aarch64-linux builder. Space/semicolon-separated nix `--builders`
# spec; see the README "Building on Apple Silicon".
NIX_BUILDERS="${SBC_NIX_BUILDERS:-}"
# Cross-compile the aarch64-linux closure on THIS host instead of dispatching to
# a native aarch64-linux builder — so macOS / x86_64-linux need no builder VM or
# remote box. Set by --cross or SBC_CROSS; optionally pin the build platform with
# SBC_BUILD_PLATFORM. Trade-off: cross artifacts aren't in the binary cache, so
# this rebuilds from source (incl. the RPi kernel). See the README.
CROSS="${SBC_CROSS:-}"
# Super-lean base image (drop the RPi sd-image rescue toolkit, docs, and default
# extra packages). Set by --lean (the sbc_application `lean` attr) or SBC_LEAN;
# exported as SBC_LEAN for the flake to read at eval. See the README.
LEAN="${SBC_LEAN:-}"
# Workspace-relative path to sbc-deploy's own nix/ flake dir, when it lives in
# the same source tree (in-repo example, or vendored in-tree). When set, builds
# inject it via `--override-input sbc-deploy path:…` so Bazel is the single
# source of the framework version — no `nix flake update` needed. Empty for
# external bazel_dep consumers, who pin the framework via their flake input.
FRAMEWORK_SUBDIR="${SBC_DEPLOY_FRAMEWORK_SUBDIR:-}"
EXTRA_ARGS=()

die() { echo "ERROR: $*" >&2; exit 1; }

# Populate FRAMEWORK_ARGS with an --override-input that points the consumer's
# `sbc-deploy` flake input at the in-tree framework (if present), so the build
# always uses the Bazel-pinned version rather than the flake.lock's github pin.
FRAMEWORK_ARGS=()
set_framework_override() {
  FRAMEWORK_ARGS=()
  [[ -n "$FRAMEWORK_SUBDIR" ]] || return 0
  local fw; fw="$(repo_root)/${FRAMEWORK_SUBDIR%/}"
  [[ -f "$fw/flake.nix" ]] || return 0
  FRAMEWORK_ARGS=(--override-input sbc-deploy "path:$fw")
}

# Populate the global BUILDER_ARGS array with nix flags that dispatch all builds
# to the configured aarch64-linux builder(s). --max-jobs 0 forbids local builds
# (the darwin host can't produce aarch64-linux outputs), while substitution +
# --builders-use-substitutes let both machines still pull from the binary cache.
BUILDER_ARGS=()
set_builder_args() {
  BUILDER_ARGS=()
  [[ -n "$NIX_BUILDERS" ]] || return 0
  echo "==> Dispatching builds to aarch64-linux builder(s): $NIX_BUILDERS" >&2
  # --max-jobs 0 forbids local builds (a darwin host can't produce
  # aarch64-linux); builders-use-substitutes lets the remote builder pull from
  # the binary cache itself.
  BUILDER_ARGS=(--max-jobs 0 --option builders-use-substitutes true --builders "$NIX_BUILDERS")
}

# When --cross / SBC_CROSS is set, export SBC_CROSS so the flake's cross seam
# (read under --impure) pins nixpkgs.buildPlatform to this host and cross-compiles
# the aarch64-linux closure locally — no aarch64-linux builder needed. Mutually
# exclusive with --builder: dispatching to a native builder is the *alternative*
# to cross-compiling, and --max-jobs 0 would forbid the local cross build.
set_cross_env() {
  [[ -n "$CROSS" ]] || return 0
  if [[ -n "$NIX_BUILDERS" ]]; then
    die "--cross and --builder are mutually exclusive: --cross builds the aarch64-linux closure on this host, --builder dispatches it to a native aarch64-linux builder. Pick one."
  fi
  export SBC_CROSS=1
  echo "==> Cross-compiling the aarch64-linux closure on $(uname -sm) (no aarch64-linux builder)." >&2
  echo "    Note: cross artifacts aren't in the binary cache, so this rebuilds from source" >&2
  echo "    (including the RPi kernel). Give the host ample RAM/disk; expect a long first build." >&2
}

# --- auto-managed linux-builder (macOS) ------------------------------------
# On Apple Silicon the host can't build the aarch64-linux image locally, so the
# default (no --cross / no --builder) is to manage the sized builder VM
# automatically: boot it on demand, dispatch the build, and shut it down after.
# It boots the packaged darwin.linux-builder's `run-builder` directly with an
# sbc-deploy-owned SSH key ($KEYS), which SKIPS create-builder's credential sync
# — that sync is the only part that needs `sudo` (it rewrites /etc/nix). So this
# is fully zero-conf: no sudo, no /etc/nix changes. Built outputs are copied back
# into the local /nix/store as usual (and rooted via gc_root_link, so re-runs are
# cached and don't need the builder at all).
BUILDER_STARTED=0
MANAGED_QEMU_PID=""
KEEP_BUILDER="${SBC_KEEP_BUILDER:-0}"
BUILDER_PORT=31022
BUILDER_HOSTKEY_B64=""

# Which managed builder VM to use, keyed off the target's board family
# ($SBC_BOARD_FAMILY, exported by launch.sh). An amd64 (x86_64) target needs an
# x86_64-linux builder; everything else uses the native aarch64-linux twin. Three
# knobs: the builder flake attr to boot, the system advertised on the --builders
# line, the qemu binary the VM runs as (for PID match/teardown), and how long to
# wait for sshd (an x86 guest under QEMU TCG on Apple Silicon boots slowly).
case "${SBC_BOARD_FAMILY:-}" in
  x86_64)
    BUILDER_ATTR="linux-builder-x86"
    BUILDER_SYSTEM="x86_64-linux"
    BUILDER_QEMU="qemu-system-x86_64"
    BUILDER_SSH_WAIT=300
    ;;
  *)
    BUILDER_ATTR="linux-builder"
    BUILDER_SYSTEM="aarch64-linux"
    BUILDER_QEMU="qemu-system-aarch64"
    BUILDER_SSH_WAIT=90
    ;;
esac
BUILDER_KEYS_DIR="${SBC_BUILDER_KEYS_DIR:-${XDG_CONFIG_HOME:-$HOME/.config}/sbc-deploy/builder-keys}"
# Path for the VM's disk (qcow2). run-nixos-vm defaults this to ./nixos.qcow2 in
# the CWD, which would scatter a large image into the repo. The builder is pure
# scratch (your local /nix/store is the authoritative cache — everything is copied
# back), and a qcow2 accumulates the whole substituted closure (10–20 GB) without
# shrinking on GC, so by DEFAULT the disk is EPHEMERAL: created under the cache dir
# and deleted when the auto-managed VM stops. Set SBC_BUILDER_DISK to a fixed path
# to keep it instead (persists the builder store for faster cold builds, at the
# cost of that disk space — e.g. point it at a roomy volume). --keep-builder also
# keeps the disk (the VM stays up).
if [[ -n "${SBC_BUILDER_DISK:-}" ]]; then
  BUILDER_DISK="$SBC_BUILDER_DISK"; BUILDER_DISK_EPHEMERAL=0
else
  BUILDER_DISK="${XDG_CACHE_HOME:-$HOME/.cache}/sbc-deploy/builder.qcow2"; BUILDER_DISK_EPHEMERAL=1
fi
_builder_key() { echo "$BUILDER_KEYS_DIR/builder_ed25519"; }

# Generate the sbc-deploy builder keypair once (no sudo). The VM authorizes this
# key at boot (via the KEYS virtfs mount); the nix daemon connects with it.
ensure_builder_key() {
  local key; key="$(_builder_key)"
  [[ -f "$key" && -f "$key.pub" ]] && return 0
  mkdir -p "$BUILDER_KEYS_DIR"; chmod 700 "$BUILDER_KEYS_DIR"
  echo "==> Generating sbc-deploy builder key (one-time, no sudo): $key" >&2
  rm -f "$key" "$key.pub"
  ssh-keygen -q -t ed25519 -N "" -C "sbc-deploy-builder" -f "$key"
}

builder_port_open() { nc -z -G1 localhost "$BUILDER_PORT" >/dev/null 2>&1; }

# SSH to the builder with our key; succeeds only if the running VM authorizes it.
# On success, captures the VM's host key (base64) into BUILDER_HOSTKEY_B64 for
# the inline --builders spec.
builder_probe_ourkey() {
  local kh; kh="$(mktemp)"
  if ssh -i "$(_builder_key)" -p "$BUILDER_PORT" \
        -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new \
        -o UserKnownHostsFile="$kh" -o ConnectTimeout=5 -o BatchMode=yes \
        builder@localhost true >/dev/null 2>&1; then
    BUILDER_HOSTKEY_B64="$(awk '{print $2, $3}' "$kh" | base64 | tr -d '\n')"
    rm -f "$kh"; return 0
  fi
  rm -f "$kh"; return 1
}

# Boot the sized VM in the background with our key. Resolves the builder flake
# two ways, in precedence order: an in-tree framework (--framework-subdir, for
# vendored/in-repo consumers), else the Bazel-pinned builder flake shipped in the
# target's runfiles ($SBC_BUILDER_FLAKE, set by the launcher) — so external
# bazel_dep consumers get the auto-managed builder with no in-tree copy. Returns
# non-zero if neither is available.
start_managed_builder() {
  local bflake
  if [[ -n "$FRAMEWORK_SUBDIR" ]]; then
    bflake="$(repo_root)/${FRAMEWORK_SUBDIR%/}/builder"        # in-tree / vendored framework
  elif [[ -n "${SBC_BUILDER_FLAKE:-}" ]]; then
    bflake="$(dirname "$SBC_BUILDER_FLAKE")"                    # Bazel-pinned builder from runfiles
  else
    return 1
  fi
  [[ -f "$bflake/flake.nix" ]] || return 1
  # Extract run-builder (the boot half of create-builder) so we can boot with our
  # own $KEYS and skip add-keys' sudo credential sync.
  local installer runb
  installer="$(nix build --no-link --print-out-paths "path:${bflake}#${BUILDER_ATTR}" 2>/dev/null | tail -n1)" || return 1
  [[ -n "$installer" ]] || return 1
  runb="$(grep -oE '/nix/store/[a-z0-9]+-run-builder/bin/run-builder' "$installer/bin/create-builder" | head -n1)"
  [[ -n "$runb" ]] || return 1
  echo "==> Starting auto-managed ${BUILDER_SYSTEM} builder VM (${BUILDER_ATTR}; will stop when done; --keep-builder to keep)…" >&2
  local log; log="$(repo_root)/.sbc-build/builder.log"; mkdir -p "$(dirname "$log")"
  mkdir -p "$(dirname "$BUILDER_DISK")"
  # KEYS: our key the VM authorizes; NIX_DISK_IMAGE: stable persistent disk (not
  # ./nixos.qcow2 in the CWD). run-nixos-vm cd's to a tmpdir for everything else.
  KEYS="$BUILDER_KEYS_DIR" NIX_DISK_IMAGE="$BUILDER_DISK" nohup "$runb" >"$log" 2>&1 &
  local i
  for i in $(seq 1 180); do builder_port_open && break; sleep 1; done
  builder_port_open || { echo "ERROR: builder VM did not come up on :$BUILDER_PORT (see $log)." >&2; return 1; }
  MANAGED_QEMU_PID="$(pgrep -f "${BUILDER_QEMU}.*hostfwd=tcp::${BUILDER_PORT}-" | head -n1)"
  BUILDER_STARTED=1
}

# Shut down a builder VM we started (no-op if we didn't, or if --keep-builder).
# Wired to EXIT so it runs on any exit path.
stop_managed_builder() {
  [[ "$BUILDER_STARTED" == 1 ]] || return 0
  if [[ "$KEEP_BUILDER" == 1 ]]; then
    echo "==> Leaving builder VM running (--keep-builder). Stop it later with: pkill -f 'hostfwd=tcp::${BUILDER_PORT}-'" >&2
    return 0
  fi
  echo "==> Stopping auto-managed builder VM…" >&2
  if [[ -n "$MANAGED_QEMU_PID" ]]; then kill "$MANAGED_QEMU_PID" 2>/dev/null || true
  else pkill -f "${BUILDER_QEMU}.*hostfwd=tcp::${BUILDER_PORT}-" 2>/dev/null || true; fi
  BUILDER_STARTED=0
  # Reclaim the scratch disk (qcow2 doesn't shrink on in-VM GC). Kept only if the
  # user pinned a fixed SBC_BUILDER_DISK. Give qemu a moment to release the file.
  if [[ "${BUILDER_DISK_EPHEMERAL:-0}" == 1 && -f "$BUILDER_DISK" ]]; then
    sleep 1
    rm -f "$BUILDER_DISK" && echo "==> Reclaimed ephemeral builder disk (set SBC_BUILDER_DISK to keep it)." >&2
  fi
}

# Wait until the builder actually answers SSH auth with our key (sshd readiness
# lags the port opening at boot), capturing the host key en route. Returns 0 once
# ready, 1 on timeout. This is what avoids the race where we dispatch before the
# VM can authenticate.
wait_builder_ready() {
  local secs="${1:-90}" i
  for i in $(seq 1 "$secs"); do
    builder_probe_ourkey && return 0
    sleep 1
  done
  return 1
}

_set_managed_builder_args() {
  BUILDER_ARGS=(--max-jobs 0 --option builders-use-substitutes true \
    --builders "ssh-ng://builder@linux-builder ${BUILDER_SYSTEM} $(_builder_key) 6 - big-parallel,kvm,benchmark - $BUILDER_HOSTKEY_B64")
  echo "==> Using auto-managed ${BUILDER_SYSTEM} builder VM." >&2
}

# macOS default backend: ensure a builder VM that accepts our key is up, then
# point BUILDER_ARGS at it. If a builder is already up but doesn't accept our key
# (e.g. one the user started by hand), defer to the globally-configured builders.
ensure_managed_builder() {
  [[ "$(uname -s)" == "Darwin" ]] || return 0
  ensure_builder_key
  trap _sbc_on_exit EXIT   # stop builder (no-op unless started) + clean secret temp
  if builder_port_open; then
    # Something's already listening. Give it a short window to accept our key
    # (it might be one we left running); otherwise defer to global config.
    if wait_builder_ready 10; then _set_managed_builder_args; return 0; fi
    echo "==> A builder on :$BUILDER_PORT doesn't accept the sbc-deploy key; using globally-configured builders." >&2
    return 0
  fi
  start_managed_builder || {
    echo "==> Could not auto-start a builder; deferring to globally-configured builders." >&2
    echo "    (Auto-start needs the builder flake: run via the sbc_application-generated target (ships it in runfiles), pass --framework-subdir, or use --builder/--cross.)" >&2
    return 0
  }
  # Our VM's port is up; now wait for sshd to accept our key before dispatching.
  # x86 guests under QEMU TCG boot slowly, so the wait scales with the family.
  if wait_builder_ready "$BUILDER_SSH_WAIT"; then
    _set_managed_builder_args
  else
    echo "ERROR: builder VM booted but SSH with the sbc-deploy key never became ready (see .sbc-build/builder.log)." >&2
  fi
}

# Does realising this flake ref actually require building anything (vs. being
# fully cached or substitutable)? A `--dry-run` plans without building; "will be
# built" means real work — the only case that needs a builder. "will be fetched"
# (substitutes) and an empty plan do not. Cheap (a few seconds of eval), and it's
# what lets a cached re-run skip the builder VM entirely.
needs_realisation() {
  local ref="$1" out
  # Capture then glob-match rather than pipe to `grep -q`: under `set -o
  # pipefail`, grep -q closes the pipe on first match, nix gets SIGPIPE (exit
  # 141), and the pipeline is reported as failed — which made this flakily return
  # "nothing to build" even when there was.
  out="$(nix build --dry-run \
    ${FRAMEWORK_ARGS[@]+"${FRAMEWORK_ARGS[@]}"} \
    ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} \
    --impure --accept-flake-config "$ref" 2>&1)" || true
  [[ "$out" == *"will be built"* ]]
}

# Choose the build backend for realising $1 (a flake ref). Explicit --cross or
# --builder win. Otherwise, on macOS, auto-manage the sized VM — but only spin it
# up when a build is actually needed, so fully-cached re-runs stay builder-free.
prepare_backend() {
  local ref="$1"
  set_framework_override
  if [[ -n "$CROSS" ]]; then set_cross_env; return 0; fi
  if [[ -n "$NIX_BUILDERS" ]]; then set_builder_args; return 0; fi
  [[ "$(uname -s)" == "Darwin" ]] || return 0
  if needs_realisation "$ref"; then
    ensure_managed_builder
  else
    echo "==> Fully cached — nothing to build, no builder needed." >&2
  fi
}

# Best-effort push of a realised store path's closure to a binary cache, so future
# builds/deploys substitute it (from the cache, over the local network) instead of
# rebuilding or re-uploading from this machine. Opt-in via SBC_ATTIC_CACHE
# ("<server>:<cache>"); SBC_ATTIC_ENDPOINT enables a self-contained login. Runs even
# on a fully-cached build (the path is realised locally, no builder) so the cache
# stays warm; a repeat push of already-present paths is a fast no-op. Never fails the
# build — this is a "try and push".
#
# By default the push runs in the BACKGROUND, detached from this script: a big
# closure (a multi-GB installer ISO over a slow uplink) can take tens of minutes, and
# nothing after the build needs it — the image write / closure copy only read the
# already-realised local store path (gc-rooted, so it can't be collected mid-push).
# It keeps going after this script exits and ignores SIGINT/SIGHUP, so a Ctrl-C at
# the flash prompt or closing the terminal doesn't abort it. Output goes to
# .sbc-build/attic-push-<project>.log. SBC_ATTIC_PUSH selects the mode:
#   background (default) | foreground (block until done, output inline) | off
maybe_push_cache() {
  local path="$1"
  [[ -n "${SBC_ATTIC_CACHE:-}" && -n "$path" ]] || return 0
  local mode="${SBC_ATTIC_PUSH:-background}"
  case "$mode" in
    off) echo "==> SBC_ATTIC_PUSH=off; not pushing to attic cache '$SBC_ATTIC_CACHE'." >&2; return 0 ;;
    foreground|background) ;;
    *) echo "==> Unknown SBC_ATTIC_PUSH='$mode' (background|foreground|off); using background." >&2; mode=background ;;
  esac
  if [[ "$mode" == foreground ]]; then
    echo "==> Pushing $path closure to attic cache '$SBC_ATTIC_CACHE' (best-effort)…" >&2
    _attic_push "$path"
    return 0
  fi
  local log; log="$(repo_root)/.sbc-build/attic-push-${PROJECT:-sbc}.log"
  mkdir -p "$(dirname "$log")"
  # `trap '' INT HUP` in the subshell is inherited (as SIG_IGN) by attic across exec,
  # so the terminal's Ctrl-C / hangup — delivered to this whole process group, as a
  # non-interactive script has no job control — can't take the push down with it.
  ( trap '' INT HUP; { echo "== $(date '+%F %T') push $path -> $SBC_ATTIC_CACHE"; _attic_push "$path"; echo "== $(date '+%F %T') done"; } >"$log" 2>&1 ) &
  local pid=$!
  disown "$pid" 2>/dev/null || true
  echo "==> Pushing $path closure to attic cache '$SBC_ATTIC_CACHE' in the background (pid $pid; log: $log). SBC_ATTIC_PUSH=foreground to wait for it." >&2
}

# The login + push itself (shared by both modes). Never fails the caller.
_attic_push() {
  local path="$1" attic
  if command -v attic >/dev/null 2>&1; then attic=(attic); else attic=(nix run nixpkgs#attic-client --); fi
  if [[ -n "${SBC_ATTIC_ENDPOINT:-}" ]]; then
    "${attic[@]}" login "${SBC_ATTIC_CACHE%%:*}" "$SBC_ATTIC_ENDPOINT" >/dev/null 2>&1 \
      || echo "==> attic login failed; skipping cache push." >&2
  fi
  "${attic[@]}" push "$SBC_ATTIC_CACHE" "$path" \
    || echo "==> attic push failed (continuing; deploy is unaffected)." >&2
}

# --- resolve paths against the real source tree ----------------------------
repo_root() {
  if [[ -n "${BUILD_WORKSPACE_DIRECTORY:-}" ]]; then
    echo "$BUILD_WORKSPACE_DIRECTORY"
  else
    # Direct invocation (not via `bazel run`): assume CWD is the repo root.
    pwd
  fi
}

# The directory nix builds the flake from. When the consumer declared flake_srcs,
# the launcher staged a hermetic TreeArtifact and exported $SBC_FLAKE_DIR — build
# from THAT (only the intended sources, deterministic). Otherwise fall back to the
# live workspace subdir (legacy, non-hermetic: a mutable file under the flake dir
# can leak into the narHash). Only the nix build uses this; repo-root-relative
# bookkeeping (secrets, gc roots) still keys off $FLAKE_SUBDIR.
flake_build_dir() {
  if [[ -n "${SBC_FLAKE_DIR:-}" ]]; then
    # nix caches `path:` flake sources keyed on the PATH, but Bazel gives the
    # staged TreeArtifact a STABLE bazel-out path across deploys while its content
    # changes — so nix can serve a stale eval (and pin an old daemon). Copy it to a
    # CONTENT-ADDRESSED scratch dir: identical content reuses the same path (eval
    # cache hit, fast), any change lands on a fresh path (never stale). Content is
    # deterministic, so the derivations still are.
    local h base dst
    # Resolve the scratch base to its PHYSICAL path first. On macOS $TMPDIR is under
    # /var/folders/… and /var is a symlink to /private/var; nix refuses a `path:` flake
    # input whose path traverses a symlink ("error: path '…/var…' is a symlink"). pwd -P
    # canonicalizes it so the staged flake dir is symlink-free.
    base="$(cd "${TMPDIR:-/tmp}" 2>/dev/null && pwd -P)" || base="/tmp"
    h="$(cd "$SBC_FLAKE_DIR" && find . -type f -exec sha256sum {} + | LC_ALL=C sort | sha256sum | cut -c1-32)"
    dst="$base/sbc-flakesrc-$h"
    if [[ ! -e "$dst" ]]; then
      rm -rf "$dst.partial.$$"
      cp -rL "$SBC_FLAKE_DIR" "$dst.partial.$$"
      # cp -rL preserves the source mode, and the Bazel-staged TreeArtifact is read-only
      # (dirs r-xr-xr-x). macOS rename(2) needs write permission on the directory being
      # moved, so without this the mv below fails on EVERY run, and the fallback rm can't
      # unlink from the read-only dirs — leaving a half-staged dir while the function
      # still returned $dst, so nix got a path that was never created ("does not exist").
      chmod -R u+w "$dst.partial.$$"
      if [[ -e "$dst" ]]; then
        rm -rf "$dst.partial.$$"  # another run won the race; use theirs
      else
        mv "$dst.partial.$$" "$dst" 2>/dev/null || rm -rf "$dst.partial.$$"
      fi
    fi
    [[ -d "$dst" ]] || die "failed to stage the flake source at $dst (see cp/mv errors above)"
    echo "$dst"
  else
    echo "$(repo_root)/$FLAKE_SUBDIR"
  fi
}

# --- argument parsing (recognized flags consumed, rest passed to nix) -------
parse_common_flags() {
  local a
  while [[ $# -gt 0 ]]; do
    a="$1"
    case "$a" in
      --project)      PROJECT="$2"; shift 2 ;;
      --flake-subdir) FLAKE_SUBDIR="$2"; shift 2 ;;
      --attr)         IMAGE_ATTR="$2"; shift 2 ;;
      --hostname)     HOSTNAME_ATTR="$2"; shift 2 ;;
      --nixos-attr)   NIXOS_ATTR="$2"; shift 2 ;;
      --detect-cmd)   export SBC_DETECT_CMD="$2"; shift 2 ;;  # update: remote probe echoing SBC_* caps
      --running-caps-cmd) export SBC_RUNNING_CAPS_CMD="$2"; shift 2 ;;  # deploy/update: infer a legacy system's SBC_* build flags
      --framework-subdir) FRAMEWORK_SUBDIR="$2"; shift 2 ;;
      --secrets-dir)  SECRETS_DIR_OVERRIDE="$2"; shift 2 ;;
      --authkey-file) TS_AUTHKEY_FILE="$2"; shift 2 ;;  # seed_tailscale: path to the tailscale auth key
      --device)          DEVICE="$2"; shift 2 ;;
      --no-write|--no_write) WRITE=0; shift ;;
      --user)            DEPLOY_USER="$2"; shift 2 ;;
      --builder)         # append; nix separates multiple builders with ';'
                         NIX_BUILDERS="${NIX_BUILDERS:+$NIX_BUILDERS ; }$2"; shift 2 ;;
      --cross)           CROSS=1; shift ;;
      --lean)            LEAN=1; shift ;;
      --keep-builder)    KEEP_BUILDER=1; shift ;;
      --tailscale-ssh)   TAILSCALE_SSH=1; shift ;;  # deploy_live: auth via tailnet identity, no deploy key
      --)                # everything after `--` is forwarded verbatim to nix
                         shift
                         while [[ $# -gt 0 ]]; do EXTRA_ARGS+=("$1"); shift; done ;;
      -*)                die "unrecognized option '$a'. Recognized: --device <dev>, --no-write, --hostname <name>, --user <name>, --builder <spec>, --cross, --lean, --keep-builder, --tailscale-ssh. To pass flags to nix, put them after a literal '--' (e.g. '-- -- --dry-run')." ;;
      *)                 POSITIONAL+=("$a"); shift ;;
    esac
  done
}

secrets_dir() {
  if [[ -n "$SECRETS_DIR_OVERRIDE" ]]; then
    echo "$SECRETS_DIR_OVERRIDE"
  else
    # Default: a `secrets/` dir alongside (one level up from) the flake dir, so
    # it stays OUTSIDE the flake's store closure. eval reads the pubkey via the
    # SBC_DEPLOY_PUBKEY_FILE env var + `--impure` (see ssh-deploy.nix), which
    # keeps the private half from ever being copied into /nix/store.
    echo "$(repo_root)/${FLAKE_SUBDIR%/}/../secrets"
  fi
}

# Path for a persistent GC-root out-link, under a gitignored dir in the source
# tree. Rooting a build's output keeps its WHOLE closure alive through Nix
# garbage collection — crucially the config-specific derivations (the image, the
# app, root-authorized_keys, the systemd/NetworkManager units) that live in NO
# binary cache. Without a root (`--no-link`) those outputs are unrooted, Nix's GC
# (aggressive under Determinate) reaps them, and every "already built" re-run has
# to rebuild them on the linux builder. With the root, an unchanged re-run
# rebuilds nothing and doesn't touch the builder at all. Name is per project+attr
# so distinct targets (image_sd vs image_sd_base) don't clobber each other.
gc_root_link() {
  local dir; dir="$(repo_root)/.sbc-build"
  mkdir -p "$dir"
  echo "$dir/${PROJECT}.$(printf '%s' "$1" | tr '/.' '__')"
}

# ---------------------------------------------------------------------------
# keys — deploy SSH key management (ed25519 pair).
# ---------------------------------------------------------------------------
# Transient store for secrets fetched on demand from a client secret_tool: a 0600
# dir, shredded + removed on exit, so a fetched deploy key never persists on disk.
_secret_tmpdir_init() {
  [[ -n "${SECRET_TMPDIR:-}" ]] && return 0
  SECRET_TMPDIR="$(mktemp -d "${TMPDIR:-/tmp}/sbc-secret.XXXXXX")" || die "could not create a temp dir for fetched secrets"
  chmod 700 "$SECRET_TMPDIR"
  trap _sbc_on_exit EXIT
}
_secret_tmpdir_cleanup() {
  [[ -n "${SECRET_TMPDIR:-}" && -d "$SECRET_TMPDIR" ]] || return 0
  find "$SECRET_TMPDIR" -type f -exec sh -c 'command -v shred >/dev/null 2>&1 && shred -u "$@" 2>/dev/null || rm -f "$@"' _ {} + 2>/dev/null || true
  rm -rf "$SECRET_TMPDIR" 2>/dev/null || true
  SECRET_TMPDIR=""
}
# One EXIT handler for both the managed builder and any fetched-secret temp dir, so
# neither trap clobbers the other (bash keeps only the last-set EXIT trap).
_sbc_on_exit() { stop_managed_builder; _secret_tmpdir_cleanup; }

# key_paths [host]: a board with a key of its own (secrets/deploy_key.<host>, <host>
# without its domain) is reached with that one, and a deploy makes it the only key the
# board's config trusts. Every other board uses the shared secrets/deploy_key.
key_paths() {
  SECRETS="$(secrets_dir)"
  local host="${1:-}" own
  own="$SECRETS/deploy_key.${host%%.*}"
  if [[ -n "$host" && -f "$own" ]]; then
    PRIV="$own"; PUB="$own.pub"
    [[ -f "$PUB" ]] || die "$PRIV has no public half ($PUB)"
    return 0
  fi
  PRIV="$SECRETS/deploy_key"
  PUB="$SECRETS/deploy_key.pub"
  # If a client secret tool is bound and no local deploy key exists, fetch it on
  # demand into the transient dir (never persisted in secrets/). The rest of the
  # script uses $PRIV/$PUB unchanged; only their location differs. The public half
  # (baked into the image via SBC_DEPLOY_PUBKEY_FILE) is derived, not fetched.
  if [[ -n "${SBC_SECRET_TOOL:-}" && ! -f "$PRIV" ]]; then
    _secret_tmpdir_init
    PRIV="$SECRET_TMPDIR/deploy_key"
    PUB="$SECRET_TMPDIR/deploy_key.pub"
    if [[ ! -f "$PRIV" ]]; then
      ( umask 077; "$SBC_SECRET_TOOL" deploy-key > "$PRIV" ) \
        || die "secret tool ($SBC_SECRET_TOOL) failed to provide 'deploy-key'"
      chmod 600 "$PRIV"
      ssh-keygen -y -f "$PRIV" > "$PUB" 2>/dev/null \
        || die "could not derive the public key from the fetched deploy-key"
    fi
  fi
}

keys_init() {
  key_paths
  mkdir -p "$SECRETS"; chmod 700 "$SECRETS"
  if [[ -f "$PRIV" ]]; then
    echo "Deploy key already exists at $PRIV (use 'rotate' to replace)." >&2
    return 0
  fi
  ssh-keygen -t ed25519 -N "" -C "${PROJECT}-deploy" -f "$PRIV"
  chmod 600 "$PRIV"; chmod 644 "$PUB"
  echo "Generated deploy key:"; echo "  private: $PRIV"; echo "  public : $PUB"
}

keys_ensure() { key_paths; [[ -f "$PUB" ]] || keys_init; }

keys_rotate() {
  key_paths
  if [[ -f "$PRIV" ]]; then
    # Timestamp comes from `date`; harmless for a backup suffix.
    ts="$(date +%Y%m%d%H%M%S)"
    mv "$PRIV" "$PRIV.bak.$ts"
    [[ -f "$PUB" ]] && mv "$PUB" "$PUB.bak.$ts"
    echo "Backed up old key with suffix .bak.$ts" >&2
  fi
  keys_init
  cat >&2 <<EOF

Rotation complete. To finish rotating a FIELDED board:
  1. Re-image it (the *.image_sd target), OR
  2. While you still have access with the OLD key, run the *.deploy_live target
     (the new pubkey is baked into the rebuilt config), then remove the old key
     from the board's root authorized_keys.
EOF
}

cmd_keys() {
  local action="${POSITIONAL[0]:-}"
  case "$action" in
    init)   keys_init ;;
    ensure) keys_ensure ;;
    rotate) keys_rotate ;;
    path)   key_paths; echo "private: $PRIV"; echo "public : $PUB" ;;
    pub)    key_paths; cat "$PUB" ;;
    *) echo "usage: keys {init|ensure|rotate|path|pub}" >&2; exit 2 ;;
  esac
}

# ---------------------------------------------------------------------------
# image — build the SD image and optionally flash it.
# ---------------------------------------------------------------------------
cmd_image() {
  [[ -n "$FLAKE_SUBDIR" ]] || die "--flake-subdir not set (the sbc_deploy macro sets this)."
  command -v nix >/dev/null 2>&1 || die "'nix' not found. Build the image on a host with Nix (flakes enabled)."

  local flake_dir; flake_dir="$(flake_build_dir)"
  key_paths

  echo "==> Ensuring deploy SSH key exists (public half is baked into the image)"
  keys_ensure

  # ssh-deploy.nix reads the pubkey from this absolute path at eval time; --impure
  # lets eval reach it (the key lives outside the flake root on purpose).
  export SBC_DEPLOY_PUBKEY_FILE="$PUB"

  prepare_backend "path:${flake_dir}#${IMAGE_ATTR}"

  echo "==> Building image: path:${flake_dir}#${IMAGE_ATTR}"
  # Capture the store output path from --print-out-paths (stdout); build progress
  # stays on stderr. Avoids `readlink -f`, which BSD/macOS doesn't support.
  # ${arr[@]+…} guards the empty-array-under-`set -u` case on bash 3.2 (macOS).
  local out img gclink
  gclink="$(gc_root_link "$IMAGE_ATTR")"
  out="$(nix build \
    ${FRAMEWORK_ARGS[@]+"${FRAMEWORK_ARGS[@]}"} \
    ${BUILDER_ARGS[@]+"${BUILDER_ARGS[@]}"} \
    ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} \
    --impure --accept-flake-config --out-link "$gclink" --print-out-paths \
    "path:${flake_dir}#${IMAGE_ATTR}" | tail -n1)"
  [[ -n "$out" ]] || die "nix build produced no output path."
  maybe_push_cache "$out"
  # The output is a DIRECTORY (itself named …img.zst); the actual artifact is a
  # file inside it — an SD image (sd-image/*.img.zst) for the Raspberry Pi family,
  # or a bootable install USB (iso/*.iso) for the amd64 family. Restrict to
  # -type f so we don't pick the directory.
  img="$(find "$out" -maxdepth 2 -type f \( -name '*.img' -o -name '*.img.zst' -o -name '*.iso' \) | head -n1)"
  [[ -n "$img" ]] || die "no .img/.img.zst/.iso file found under $out."
  echo "==> Built image: $img"

  if [[ $WRITE -eq 0 || -z "$DEVICE" ]]; then
    echo "Not writing to a device. Re-run with --device to flash, e.g.:"
    echo "  Linux:  bazel run … -- --device /dev/sdX"
    echo "  macOS:  diskutil list   # find the card, then --device /dev/diskN"
    return 0
  fi

  flash_image "$img" "$DEVICE"
}

# Stream the image bytes to stdout, decompressing .zst on the fly and, when pv is
# available, through pv for a progress bar/ETA. pv reads the (compressed) file
# directly so it auto-sizes the bar.
stream_image() {
  local img="$1" pv="$2" zstd="$3" have_pv="$4"
  if [[ "$have_pv" == 1 ]]; then
    if [[ "$img" == *.zst ]]; then "$pv" "$img" | "$zstd" -dc; else "$pv" "$img"; fi
  else
    if [[ "$img" == *.zst ]]; then "$zstd" -dc "$img"; else cat "$img"; fi
  fi
}

# Write an image (raw or .zst) to a block device, cross-platform (Linux + macOS).
flash_image() {
  local img="$1" device="$2"
  local os; os="$(uname -s)"

  # Prefer the bundled tools (SBC_ZSTD/SBC_PV, from the launcher), else PATH.
  local zstd="${SBC_ZSTD:-zstd}" pv="${SBC_PV:-pv}"
  if [[ "$img" == *.zst ]]; then
    command -v "$zstd" >/dev/null 2>&1 \
      || die "zstd not found to decompress the image. Install it (nix profile install nixpkgs#zstd, or brew/apt install zstd)."
  fi
  local have_pv=0
  command -v "$pv" >/dev/null 2>&1 && have_pv=1

  echo "!!  About to OVERWRITE $device with the $PROJECT image."
  if [[ "$os" == "Darwin" ]]; then diskutil list "$device" || true; else lsblk "$device" || true; fi
  read -r -p "Type the device path again to confirm ($device): " confirm
  [[ "$confirm" == "$device" ]] || die "Mismatch; aborting."

  if [[ "$os" == "Darwin" ]]; then
    # Unmount (not eject) so the raw device stays open; write to the raw node
    # (/dev/rdiskN) with a lowercase-suffix block size (BSD dd).
    sudo diskutil unmountDisk "$device" || true
    local rdev="/dev/r${device#/dev/}"
    echo "==> Writing to $rdev (raw)…"
    [[ $have_pv -eq 1 ]] || echo "   (no pv; press Ctrl-T for progress)"
    stream_image "$img" "$pv" "$zstd" "$have_pv" | sudo dd of="$rdev" bs=4m
    sync
    sudo diskutil eject "$device" || true
  else
    echo "==> Writing to $device…"
    if [[ $have_pv -eq 1 ]]; then
      # pv shows the progress bar; keep dd quiet but flush at the end.
      stream_image "$img" "$pv" "$zstd" "$have_pv" | sudo dd of="$device" bs=4M conv=fsync
    else
      stream_image "$img" "$pv" "$zstd" "$have_pv" | sudo dd of="$device" bs=4M status=progress conv=fsync
    fi
    sync
  fi
  echo "==> Done. Insert the card into the board and boot."
}

# ---------------------------------------------------------------------------
# Build profile — round-tripping the build-affecting SBC_* capability flags.
#
# A consumer's flake reads capability knobs from the environment at (impure)
# eval, e.g. SBC_AP_DONGLE=1. Those values used to live only in the operator's
# shell: `update` restored just what someone had hand-written into
# /var/lib/sbc/profile, so a board deployed with a flag the profile lacked was
# silently rebuilt WITHOUT it on the next `update`. Three pieces close that:
#
#   1. RECORD. The consumer's config bakes the flags it was evaluated with into
#      the closure as /etc/sbc/build-profile (KEY=VALUE SBC_* lines, normalized
#      so that exporting them reproduces the build — e.g. "0", not ""). The
#      running system therefore always says what it was built with, from
#      image_sd, deploy_live or update alike. After every successful switch the
#      deploy also merges that record into /var/lib/sbc/profile, so the committed
#      profile tracks the board (other lines in it are kept).
#   2. RESTORE. `update` takes each flag from (highest first): the operator's
#      environment > the committed profile > the running system's record. A board
#      deployed before the record existed has none; the consumer may supply
#      `running_caps_cmd`, a remote probe that infers the flags from the running
#      config (printed as the same KEY=VALUE lines). A flag only the running system
#      knows is adopted — loudly when it was inferred. The committed profile and
#      the running system disagreeing (with no operator override) is REFUSED: one
#      of them is stale, and only the operator knows which.
#   3. GUARD. After the build and BEFORE the copy/switch, the new closure's record
#      is compared with the running system's. A flag that would change, and that
#      the operator did not set explicitly in the environment, aborts the deploy —
#      in deploy_live too, where every flag comes from the operator's env. Flags
#      only one side knows are ignored (a consumer may add or retire flags).
# Escape hatch for a deliberate re-commission without exporting each flag:
# SBC_SKIP_PROFILE_CHECK=1.
# ---------------------------------------------------------------------------
BUILD_PROFILE_PATH="/etc/sbc/build-profile"   # in the closure: $toplevel/etc/sbc/build-profile
COMMITTED_PROFILE_PATH="/var/lib/sbc/profile"

# SBC_* names the OPERATOR exported, snapshotted at dispatch (before this script
# exports anything of its own). Space-separated with leading/trailing spaces.
OPERATOR_SBC_KEYS=" "

# Normalize profile text: keep only well-formed `SBC_NAME=value` lines (CR and
# surrounding whitespace stripped), last assignment of a key wins.
profile_normalize() {
  printf '%s\n' "$1" | tr -d '\r' \
    | sed -n 's/^[[:space:]]*\(SBC_[A-Za-z0-9_]*\)=\(.*\)$/\1=\2/p' \
    | sed 's/[[:space:]]*$//' \
    | awk -F= '{ if (!($1 in v)) o[n++] = $1; v[$1] = substr($0, length($1) + 2) }
               END { for (i = 0; i < n; i++) print o[i] "=" v[o[i]] }'
}

# profile_keys <text>: the SBC_* keys, in first-seen order.
profile_keys() { profile_normalize "$1" | sed 's/=.*//'; }

# profile_get <text> <key>: print the value; return 1 when the key is absent.
profile_get() {
  local line
  while IFS= read -r line; do
    [[ "$line" == "$2="* ]] && { printf '%s' "${line#*=}"; return 0; }
  done < <(profile_normalize "$1")
  return 1
}

# profile_merge <base> <overlay>: base with each overlay key replaced in place or
# appended. Non-SBC lines of base (comments) are dropped; order is preserved.
profile_merge() {
  local base overlay k v out=""
  base="$(profile_normalize "$1")"; overlay="$(profile_normalize "$2")"
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    if v="$(profile_get "$overlay" "$k")"; then out+="$k=$v"$'\n'
    else out+="$k=$(profile_get "$base" "$k")"$'\n'; fi
  done < <(profile_keys "$base")
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    profile_get "$base" "$k" >/dev/null || out+="$k=$(profile_get "$overlay" "$k")"$'\n'
  done < <(profile_keys "$overlay")
  printf '%s' "$out"
}

operator_set() { [[ "$OPERATOR_SBC_KEYS" == *" $1 "* ]]; }

# plan_caps <committed> <running> <running_src>: decide each capability flag for
# `update`. running_src is "record" (the running closure's build-profile), "probe"
# (inferred by running_caps_cmd) or "none". Pure; prints one action per line:
#   SET <key> <value> <from>          export it (from = committed|record|probe)
#   OVERRIDE <key> <operator> <other> operator env wins (other = the value it replaces, or "")
#   CONFLICT <key> <committed> <running>  refuse unless SBC_SKIP_PROFILE_CHECK=1
plan_caps() {
  local committed="$1" running="$2" src="$3" k c r keys
  keys="$( { profile_keys "$committed"; profile_keys "$running"; } | awk '!seen[$0]++')"
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    local has_c=0 has_r=0; c=""; r=""
    c="$(profile_get "$committed" "$k")" && has_c=1
    r="$(profile_get "$running" "$k")" && has_r=1
    if operator_set "$k"; then
      if (( has_r )); then echo "OVERRIDE $k ${!k} $r"; else echo "OVERRIDE $k ${!k} $c"; fi
    elif (( has_c && has_r )) && [[ "$c" != "$r" ]]; then
      echo "CONFLICT $k $c $r"
    elif (( has_c )); then
      echo "SET $k $c committed"
    else
      echo "SET $k $r $src"
    fi
  done <<< "$keys"
}

# diff_build_profiles <running> <new>: the pre-switch guard. Pure; for each key
# BOTH records carry whose value differs, prints
#   CHANGE <key> <old> <new>   the operator set it explicitly — a deliberate change
#   BLOCK <key> <old> <new>    nobody asked for it — refuse
diff_build_profiles() {
  local old="$1" new="$2" k o n
  while IFS= read -r k; do
    [[ -n "$k" ]] || continue
    o="$(profile_get "$old" "$k")" || continue
    n="$(profile_get "$new" "$k")" || continue
    [[ "$o" == "$n" ]] && continue
    if operator_set "$k"; then echo "CHANGE $k $o $n"; else echo "BLOCK $k $o $n"; fi
  done < <(profile_keys "$old")
}

# Read what the RUNNING system was built with, once per run: its closure's
# build-profile record, else the consumer's inference probe. Sets RUNNING_CAPS
# (normalized text) and RUNNING_CAPS_SRC (record|probe|none).
RUNNING_CAPS=""
RUNNING_CAPS_SRC=""
fetch_running_caps() {
  local target="$1" ssh_opts="$2" out
  [[ -n "$RUNNING_CAPS_SRC" ]] && return 0
  # shellcheck disable=SC2086
  out="$(ssh $ssh_opts "$target" "cat $BUILD_PROFILE_PATH 2>/dev/null" || true)"
  out="$(profile_normalize "$out")"
  if [[ -n "$out" ]]; then
    RUNNING_CAPS="$out"; RUNNING_CAPS_SRC="record"
    echo "==> Running system's build profile ($BUILD_PROFILE_PATH): $(tr '\n' ' ' <<< "$out")"
    return 0
  fi
  if [[ -n "${SBC_RUNNING_CAPS_CMD:-}" ]]; then
    # shellcheck disable=SC2086
    out="$(ssh $ssh_opts "$target" "$SBC_RUNNING_CAPS_CMD" 2>/dev/null || true)"
    out="$(profile_normalize "$out")"
    if [[ -n "$out" ]]; then
      RUNNING_CAPS="$out"; RUNNING_CAPS_SRC="probe"
      echo "==> Running system predates $BUILD_PROFILE_PATH; inferred its flags from its config: $(tr '\n' ' ' <<< "$out")"
      return 0
    fi
  fi
  RUNNING_CAPS=""; RUNNING_CAPS_SRC="none"
  echo "==> Running system records no build profile ($BUILD_PROFILE_PATH) and none could be inferred; capability flags are not checked against it." >&2
}

# Pre-switch guard: compare the freshly built closure's record with the running
# system's. Dies on any flag change the operator did not ask for.
check_build_profile_change() {
  local toplevel="$1" new_profile="$2" line act k o n blocked=""
  [[ -n "$new_profile" ]] || {
    echo "==> The new closure records no build profile ($BUILD_PROFILE_PATH); capability flags not checked." >&2
    return 0
  }
  [[ "$RUNNING_CAPS_SRC" == "none" || -z "$RUNNING_CAPS" ]] && return 0
  while IFS=' ' read -r act k o n; do
    [[ -n "$act" ]] || continue
    if [[ "$act" == CHANGE ]]; then
      echo "==> Capability $k: $o -> $n (explicit operator override)" >&2
    else
      blocked+="    $k: running=$o  new build=$n"$'\n'
    fi
  done < <(diff_build_profiles "$RUNNING_CAPS" "$new_profile")
  [[ -z "$blocked" ]] && { echo "==> Build profile check: the new closure keeps the running system's capability flags."; return 0; }
  if [[ "${SBC_SKIP_PROFILE_CHECK:-0}" == 1 ]]; then
    echo "==> WARNING: SBC_SKIP_PROFILE_CHECK=1 — switching despite capability changes nobody exported:" >&2
    printf '%s' "$blocked" >&2
    return 0
  fi
  printf '%s' "$blocked" >&2
  die "REFUSING to switch $DEPLOY_HOST: the new build ($toplevel) changes the capability flag(s) above from what the running system was built with ($RUNNING_CAPS_SRC), and none was set explicitly. To keep them, re-run with each one exported at its running value (e.g. $(diff_build_profiles "$RUNNING_CAPS" "$new_profile" | awk '{printf "%s=%s ", $2, $3}')); to change one deliberately, export the new value. Nothing was copied or activated."
}

# After a successful switch: merge the new closure's record into the committed
# profile, so the board's /var/lib/sbc/profile always matches what it runs.
commit_build_profile() {
  local target="$1" ssh_opts="$2" new_profile="$3" cur merged
  [[ -n "$new_profile" ]] || return 0
  # shellcheck disable=SC2086
  cur="$(ssh $ssh_opts "$target" "cat $COMMITTED_PROFILE_PATH 2>/dev/null" || true)"
  merged="$(profile_merge "$cur" "$new_profile")"
  [[ "$(profile_normalize "$cur")" == "$(profile_normalize "$merged")" ]] && return 0
  # shellcheck disable=SC2086
  if printf '%s\n' "$merged" | ssh $ssh_opts "$target" \
      "mkdir -p ${COMMITTED_PROFILE_PATH%/*} && cat > $COMMITTED_PROFILE_PATH.tmp && mv $COMMITTED_PROFILE_PATH.tmp $COMMITTED_PROFILE_PATH"; then
    echo "==> Recorded the build profile to $COMMITTED_PROFILE_PATH: $(tr '\n' ' ' <<< "$merged")"
  else
    echo "==> WARNING: could not update $COMMITTED_PROFILE_PATH on $DEPLOY_HOST (the switch itself succeeded)." >&2
  fi
}

# ---------------------------------------------------------------------------
# deploy — in-place upgrade of a running board. Rather than run nixos-rebuild
# (a Linux tool that's awkward on macOS), do the three steps it does with
# darwin-native tooling: build the system closure with `nix build` (dispatched
# to the linux builder like image builds), `nix copy` it to the board, then
# activate it over SSH. Works uniformly from Linux and macOS.
# ---------------------------------------------------------------------------
cmd_deploy() {
  [[ -n "$FLAKE_SUBDIR" ]] || die "--flake-subdir not set (the sbc_deploy macro sets this)."
  DEPLOY_HOST="${POSITIONAL[0]:-}"
  [[ -n "$DEPLOY_HOST" ]] || { echo "usage: deploy_live <host-or-ip> [--user root]" >&2; exit 2; }
  command -v nix >/dev/null 2>&1 || die "'nix' not found."
  command -v ssh >/dev/null 2>&1 || die "'ssh' not found."

  local flake_dir attr target
  flake_dir="$(flake_build_dir)"
  # Which config to build (the variant, baked by the target); NOT the identity —
  # that's $SBC_HOSTNAME_OVERRIDE from --hostname, applied above for all modes.
  attr="${NIXOS_ATTR:-$PROJECT}"
  key_paths "$DEPLOY_HOST"
  target="${DEPLOY_USER}@${DEPLOY_HOST}"
  local ssh_opts
  if [[ "$TAILSCALE_SSH" == 1 ]]; then
    # Tailscale SSH: tailscaled on both ends authenticates by tailnet identity + the
    # tailnet's ssh ACL (grant <you> -> tag on the board). No deploy key needed, so we
    # don't require $PRIV and don't pass `-i`. Pass the deploy pubkey through only if
    # one happens to exist, so a fallback key stays trusted; otherwise the board relies
    # solely on Tailscale SSH. DEPLOY_HOST should be the board's MagicDNS name.
    echo "==> Deploying over Tailscale SSH (no deploy key; tailnet identity authenticates)."
    ssh_opts="-o StrictHostKeyChecking=accept-new"
    [[ -f "$PUB" ]] && export SBC_DEPLOY_PUBKEY_FILE="$PUB"
  else
    [[ -f "$PRIV" ]] || die "deploy private key not found at $PRIV. Generate it (and image/deploy the board to trust it) with the .keys target: keys init. (Or use --tailscale-ssh to authenticate by tailnet identity instead.)"
    chmod 600 "$PRIV" 2>/dev/null || true
    ssh_opts="-i $PRIV -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"
    export SBC_DEPLOY_PUBKEY_FILE="$PUB"   # baked into the config at eval (--impure)
  fi
  export NIX_SSHOPTS="$ssh_opts"          # used by `nix copy` over ssh-ng

  # Identity is device-resident and immutable. The board's hostname is committed
  # once at commissioning (identity.nix writes it write-once to
  # /var/lib/sbc/hostname); read it back HERE and build the closure with it, so a
  # deploy_live reuses the fixed identity and can NEVER reset it to the flake's
  # baked default (the "blown away by a redeploy" failure mode). Precedence:
  #   * board already committed  -> that value wins (a stray --hostname can't
  #                                 clobber it; re-image to change identity);
  #   * uncommitted + --hostname -> commission in place as that name;
  #   * uncommitted + no flag    -> refuse (nothing safe to build).
  local committed
  # shellcheck disable=SC2086
  committed="$(ssh $ssh_opts "$target" 'cat /var/lib/sbc/hostname 2>/dev/null' | tr -d '[:space:]' || true)"
  if [[ -n "$committed" ]]; then
    if [[ -n "$HOSTNAME_ATTR" && "$HOSTNAME_ATTR" != "$committed" ]]; then
      echo "==> Board is committed as '$committed'; ignoring --hostname '$HOSTNAME_ATTR' (re-image with image_sd to change identity)." >&2
    fi
    echo "==> Identity (from board): $committed"
    export SBC_HOSTNAME_OVERRIDE="$committed"
  elif [[ -n "$HOSTNAME_ATTR" ]]; then
    echo "==> Board has no committed identity; commissioning it in place as '$HOSTNAME_ATTR'." >&2
    export SBC_HOSTNAME_OVERRIDE="$HOSTNAME_ATTR"
  else
    die "board at $DEPLOY_HOST has no committed identity (/var/lib/sbc/hostname) and no --hostname was given. Re-run with --hostname <name> to commission it in place, or (re)flash with image_sd --hostname <name>."
  fi

  # Hardware guard. The closure we're about to build/install targets board
  # $SBC_BOARD / family $SBC_BOARD_FAMILY (baked by the sbc_application target),
  # and on the Pi the kernel, firmware and device tree are board-SPECIFIC:
  # installing a Pi 5 closure onto a Pi 3 (or an x86 closure onto either) writes
  # an incompatible kernel and BRICKS THE NEXT BOOT. `update` avoids this by
  # choosing the board FROM the hardware; deploy_live is the low-level primitive
  # where the operator picks the target, so it's the path that can mismatch —
  # identify the target here (remote_hw_probe) and REFUSE a mismatch. Runs BEFORE
  # the closure build so a mismatch fails fast. Escape hatch for a deliberate
  # cross-board write (e.g. recovery): SBC_SKIP_BOARD_CHECK=1.
  #
  # Granularity differs by family, because the risk does:
  #   * raspberrypi, rockchip — verify the exact board. Each one needs its own
  #     kernel and DTB (rockchip: U-Boot extlinux FDT), so Pi5-closure-onto-Pi3
  #     is the brick case.
  #   * x86_64 — verify only the FAMILY. Every x86 target is stock nixpkgs +
  #     systemd-boot with no board-specific boot components, so there is nothing
  #     below the family to get wrong, and (see dmi_is_placeholder) the SMBIOS
  #     fields that would name the machine are routinely unprogrammed anyway.
  if [[ -n "${SBC_BOARD:-}" && "${SBC_SKIP_BOARD_CHECK:-0}" != 1 ]]; then
    local want_family hw_family hw_model hw_board hw_name
    want_family="${SBC_BOARD_FAMILY:-raspberrypi}"
    remote_hw_probe "$target" "$ssh_opts"   # sets HW_FAMILY / HW_MODEL
    hw_family="$HW_FAMILY"; hw_model="$HW_MODEL"

    if [[ -z "$hw_family" ]]; then
      echo "==> WARN: could not identify the hardware at $DEPLOY_HOST (no device-tree model, no DMI); cannot verify it is a '$SBC_BOARD' — proceeding (set SBC_SKIP_BOARD_CHECK=1 to silence)." >&2
    elif [[ "$hw_family" != "$want_family" ]]; then
      die "HARDWARE MISMATCH: $DEPLOY_HOST is $hw_family hardware, but this closure targets the '$want_family' family (board '$SBC_BOARD'). Installing it would write a kernel/bootloader the hardware cannot boot. Deploy the matching target, or force with SBC_SKIP_BOARD_CHECK=1."
    elif [[ "$want_family" == "x86_64" ]]; then
      hw_name="$(dmi_display_name "$hw_model")"
      echo "==> Board check: $DEPLOY_HOST is x86_64 (${hw_name:-no model name in SMBIOS}) — matches SBC_BOARD=$SBC_BOARD."
    else
      hw_board="$(board_from_model "$hw_model")"
      if [[ -z "$hw_board" ]]; then
        echo "==> WARN: unrecognized board model '$hw_model' (add it to board_from_model); cannot verify against SBC_BOARD=$SBC_BOARD — proceeding." >&2
      elif [[ "$hw_board" != "$SBC_BOARD" ]]; then
        die "HARDWARE MISMATCH: $DEPLOY_HOST is a '$hw_model' (board '$hw_board') but this closure targets board '$SBC_BOARD'. Installing it would write an incompatible kernel/firmware/device-tree and brick the next boot. Deploy the matching '$hw_board' target, or use \`update\` (auto-detects the board), or force with SBC_SKIP_BOARD_CHECK=1."
      else
        echo "==> Board check: $DEPLOY_HOST is a '$hw_model' — matches SBC_BOARD=$hw_board."
      fi
    fi
  fi

  # What the running system was built with (capability flags) — for the
  # pre-switch guard below. `update` already fetched it; this is a no-op then.
  fetch_running_caps "$target" "$ssh_opts"

  prepare_backend "path:${flake_dir}#nixosConfigurations.${attr}.config.system.build.toplevel"

  # 1. Build the system closure (aarch64-linux; goes to the linux builder).
  echo "==> Building system closure: path:${flake_dir}#nixosConfigurations.${attr}"
  local toplevel gclink
  gclink="$(gc_root_link "${attr}.toplevel")"
  toplevel="$(nix build \
    ${FRAMEWORK_ARGS[@]+"${FRAMEWORK_ARGS[@]}"} \
    ${BUILDER_ARGS[@]+"${BUILDER_ARGS[@]}"} \
    ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} \
    --impure --accept-flake-config --out-link "$gclink" --print-out-paths \
    "path:${flake_dir}#nixosConfigurations.${attr}.config.system.build.toplevel" | tail -n1)"
  [[ -n "$toplevel" ]] || die "failed to build the system closure."
  echo "==> Built $toplevel"
  maybe_push_cache "$toplevel"

  # Capability guard: refuse a closure whose recorded flags differ from the
  # running system's unless the operator exported the change (see "Build profile").
  local new_profile
  new_profile="$(profile_normalize "$(cat "$toplevel$BUILD_PROFILE_PATH" 2>/dev/null || true)")"
  check_build_profile_change "$toplevel" "$new_profile"

  # 2. Copy the closure to the board (root is a trusted user there).
  echo "==> Copying closure to $target"
  # --substitute-on-destination lets a board that has its own binary-cache
  # substituters (baked into its nix.settings) pull the closure from them instead of
  # receiving every path over this machine's uplink — only the paths no cache has are
  # sent. No-op when the board has no extra substituters.
  nix copy --no-check-sigs --substitute-on-destination --to "ssh-ng://${target}" "$toplevel"

  # 3. Register it as the current system generation and activate it.
  echo "==> Activating on $target (switch-to-configuration switch)"
  local rc=0 now
  # shellcheck disable=SC2086
  ssh $ssh_opts "$target" \
    "nix-env -p /nix/var/nix/profiles/system --set '$toplevel' && '$toplevel/bin/switch-to-configuration' switch" \
    || rc=$?
  # Record the flags once the board runs the new closure — also when switch-to-
  # configuration returned nonzero over an unrelated failed unit (the system
  # still switched), so the committed profile never lags what the board runs.
  # shellcheck disable=SC2086
  now="$(ssh $ssh_opts "$target" 'readlink -f /run/current-system' 2>/dev/null || true)"
  [[ "$now" == "$toplevel" ]] && commit_build_profile "$target" "$ssh_opts" "$new_profile"
  (( rc == 0 )) || die "switch-to-configuration on $DEPLOY_HOST exited $rc (see above)."
  echo "==> Switch complete on $DEPLOY_HOST."
}

# ---------------------------------------------------------------------------
# Hardware identification. Two families, two mutually exclusive identity sources
# — which is exactly what makes the family verdict trustworthy:
#
#   * raspberrypi — a device-tree platform. /proc/device-tree is populated from
#     the DTB the firmware handed the kernel, and its `model` node names the
#     board ("Raspberry Pi 5 Model B Rev 1.1"). No SMBIOS: /sys/class/dmi does
#     not exist on a Pi at all.
#   * x86_64 — boots UEFI/ACPI with no DTB, so nothing populates the device
#     tree and identity lives in SMBIOS under /sys/class/dmi/id instead.
#
# NB: on x86, /proc/device-tree may still EXIST as a symlink to an EMPTY
# /sys/firmware/devicetree/base (it does on amd-rig — the kernel builds in
# CONFIG_OF), so the presence of the path proves nothing. Only a readable
# `model` node inside it does; that is what this probes.
# ---------------------------------------------------------------------------

# Probe the target's platform over ssh in one round trip, setting HW_FAMILY
# ("raspberrypi" | "rockchip" | "x86_64" | "" when neither source answers) and
# HW_MODEL (the device-tree model string for a Pi or Rockchip board;
# "vendor|product" from DMI for x86).
HW_FAMILY=""
HW_MODEL=""
remote_hw_probe() {
  local target="$1" ssh_opts="$2" out
  HW_FAMILY=""; HW_MODEL=""
  # shellcheck disable=SC2086
  out="$(ssh $ssh_opts "$target" '
    m=$(cat /proc/device-tree/model 2>/dev/null | tr -d "\0")
    if [ -n "$m" ]; then
      # A device-tree machine is a Rockchip board when its root compatible says
      # so; everything else with a DT model is treated as a Pi, as before.
      if tr "\0" "\n" < /proc/device-tree/compatible 2>/dev/null | grep -q "^rockchip,"; then
        printf "family=rockchip\nmodel=%s\n" "$m"
      else
        printf "family=raspberrypi\nmodel=%s\n" "$m"
      fi
    elif [ -d /sys/class/dmi/id ]; then
      printf "family=x86_64\nmodel=%s|%s\n" \
        "$(cat /sys/class/dmi/id/sys_vendor 2>/dev/null)" \
        "$(cat /sys/class/dmi/id/product_name 2>/dev/null)"
    else
      printf "family=\nmodel=\n"
    fi
  ' 2>/dev/null || true)"
  HW_FAMILY="$(printf '%s\n' "$out" | sed -n 's/^family=//p' | head -n1)"
  HW_MODEL="$(printf '%s\n' "$out" | sed -n 's/^model=//p' | head -n1)"
}

# Is this DMI field a factory placeholder rather than a real name? Mini-PC OEMs
# routinely ship boards with the SMBIOS identity fields unprogrammed — amd-rig
# reports "Default string" for sys_vendor, product_name, board_name and the rest.
# Such values name nothing (countless boxes share them), so they must be treated
# as ABSENT; printing one would read like an identity the machine doesn't have.
dmi_is_placeholder() {
  case "$(printf '%s' "$1" | tr '[:upper:]' '[:lower:]')" in
    ""|"default string"|"to be filled by o.e.m."|"system product name"|\
    "system manufacturer"|"not specified"|"not applicable"|"none"|\
    "unknown"|"n/a"|"oem"|"o.e.m."|"chassis manufacturer") return 0 ;;
    *) return 1 ;;
  esac
}

# Render the "vendor|product" pair from remote_hw_probe as a human-readable name,
# dropping placeholder halves. Empty when SMBIOS carries no real identity.
dmi_display_name() {
  local vendor="${1%%|*}" product="${1#*|}" out=""
  dmi_is_placeholder "$vendor" || out="$vendor"
  if ! dmi_is_placeholder "$product"; then
    [[ -n "$out" ]] && out="$out $product" || out="$product"
  fi
  printf '%s' "$out"
}

# Map a device-tree model string (Raspberry Pi or Rockchip) to the sbc-deploy board name. This
# is how `update` picks the board FROM THE HARDWARE, so the right kernel/firmware
# closure is chosen structurally — you can't deploy a Pi 5 closure onto a Pi 3.
# Extend here as new platforms are supported.
board_from_model() {
  case "$1" in
    *"Raspberry Pi 5"*)      echo "raspberry-pi-5" ;;
    *"Raspberry Pi 4"*)      echo "raspberry-pi-4" ;;
    *"Raspberry Pi 3"*)      echo "raspberry-pi-3" ;;
    *"Raspberry Pi Zero 2"*) echo "raspberry-pi-02" ;;
    *"NanoPi R6S"*)          echo "nanopi-r6s" ;;
    # Mainline DT models: "Radxa ROCK Pi 4A+", "Radxa ROCK Pi 4B+", "Radxa ROCK 4C+".
    *"ROCK Pi 4A+"*)         echo "rock-pi-4a-plus" ;;
    *"ROCK Pi 4B+"*)         echo "rock-pi-4b-plus" ;;
    *"ROCK 4C+"*)            echo "rock-4c-plus" ;;
    *)                       echo "" ;;
  esac
}

# ---------------------------------------------------------------------------
# update — the "just make this board current" deploy. Unlike deploy_live (a
# low-level primitive where the operator picks board/caps), update reads WHAT THE
# BOARD IS and WHAT IT WAS COMMISSIONED AS, and deploys the matching closure:
#   * board platform  -> detected from the hardware (remote_hw_probe: the
#     device-tree model on a Pi, SMBIOS/DMI on x86; hardware is authoritative,
#     so you can't pick a Pi5 kernel for a Pi3),
#   * capabilities     -> read from the persisted /var/lib/sbc/profile (KEY=VALUE
#     SBC_* lines committed at provisioning), with a hybrid detect-warn: if the
#     consumer supplies SBC_DETECT_CMD, update probes the hardware and warns when
#     it disagrees with the committed profile,
#   * identity         -> reused from the board (cmd_deploy reads it).
# An operator can still override any axis by exporting SBC_BOARD / SBC_* before
# the run (that's a re-commission); an explicit value always wins over detection.
# ---------------------------------------------------------------------------
cmd_update() {
  DEPLOY_HOST="${POSITIONAL[0]:-}"
  [[ -n "$DEPLOY_HOST" ]] || { echo "usage: update <host-or-ip> [--user root]" >&2; exit 2; }
  command -v ssh >/dev/null 2>&1 || die "'ssh' not found."
  key_paths "$DEPLOY_HOST"
  [[ -f "$PRIV" ]] || die "deploy key not found at $PRIV. Generate it with the .keys target (keys init)."
  chmod 600 "$PRIV" 2>/dev/null || true
  local target="${DEPLOY_USER}@${DEPLOY_HOST}"
  local ssh_opts="-i $PRIV -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new"

  # 1. Board FROM HARDWARE (unless the operator pinned SBC_BOARD explicitly). The
  #    launcher pre-set SBC_BOARD from the target's default board; detection wins.
  if [[ -z "${SBC_BOARD_PINNED:-}" ]]; then
    local detected hw_name
    remote_hw_probe "$target" "$ssh_opts"   # sets HW_FAMILY / HW_MODEL
    [[ -n "$HW_FAMILY" ]] || die "could not identify the hardware at $DEPLOY_HOST (no readable /proc/device-tree/model, no /sys/class/dmi/id)."
    if [[ "$HW_FAMILY" == "x86_64" ]]; then
      # One board serves the whole x86_64 family (stock nixpkgs + systemd-boot,
      # no board-specific kernel/firmware/DTB), so there is nothing to detect
      # BELOW the family: keep the board the launcher baked from the target and
      # just report what the box says it is. cmd_deploy's guard still enforces
      # that this really is an x86_64 machine.
      hw_name="$(dmi_display_name "$HW_MODEL")"
      echo "==> Board (detected): x86_64 (${hw_name:-no model name in SMBIOS}) -> SBC_BOARD=${SBC_BOARD:-<unset>} (one board serves the family)"
    else
      detected="$(board_from_model "$HW_MODEL")"
      [[ -n "$detected" ]] || die "unrecognized board model '$HW_MODEL'; add it to board_from_model()."
      echo "==> Board (detected): $HW_MODEL -> SBC_BOARD=$detected"
      export SBC_BOARD="$detected"
    fi
  else
    echo "==> Board (pinned by operator): SBC_BOARD=$SBC_BOARD"
  fi

  # 2. Capabilities: operator env > committed profile > what the running system
  #    was built with (its closure's build-profile record, else the consumer's
  #    running_caps_cmd inference). See "Build profile" above.
  local committed act k v from conflicts=""
  # shellcheck disable=SC2086
  committed="$(ssh $ssh_opts "$target" "cat $COMMITTED_PROFILE_PATH 2>/dev/null" || true)"
  [[ -n "$(profile_normalize "$committed")" ]] \
    || echo "==> No committed profile on $DEPLOY_HOST ($COMMITTED_PROFILE_PATH)." >&2
  fetch_running_caps "$target" "$ssh_opts"
  while IFS=' ' read -r act k v from; do
    case "$act" in
      OVERRIDE)
        echo "==> Capability $k: operator override ('${!k}') wins${from:+ over '$from'}" ;;
      SET)
        export "$k=$v"
        case "$from" in
          committed) echo "==> Capability $k=$v (from committed profile)" ;;
          record)    echo "==> Capability $k=$v (from the running system's build profile)" ;;
          probe)
            echo "==> WARNING: capability $k=$v is NOT in $COMMITTED_PROFILE_PATH, but the running system was built with it (inferred from its config). Keeping it — without this, update would have silently dropped it. It is recorded on this switch." >&2 ;;
        esac ;;
      CONFLICT)
        conflicts+="    $k: committed profile=$v  running system=$from"$'\n' ;;
    esac
  done < <(plan_caps "$committed" "$RUNNING_CAPS" "$RUNNING_CAPS_SRC")
  if [[ -n "$conflicts" ]]; then
    printf '%s' "$conflicts" >&2
    if [[ "${SBC_SKIP_PROFILE_CHECK:-0}" == 1 ]]; then
      echo "==> WARNING: SBC_SKIP_PROFILE_CHECK=1 — using the committed profile's values above." >&2
      while IFS=' ' read -r act k v from; do
        [[ "$act" == CONFLICT ]] && export "$k=$v"
      done < <(plan_caps "$committed" "$RUNNING_CAPS" "$RUNNING_CAPS_SRC")
    else
      die "REFUSING to update $DEPLOY_HOST: its committed profile ($COMMITTED_PROFILE_PATH) and the running system ($RUNNING_CAPS_SRC) disagree on the capability flag(s) above, so one of them is stale. Export the value you want for each (e.g. KEY=<value> bazel run …update -- $DEPLOY_HOST); it is recorded on the switch."
    fi
  fi

  # 3. Hybrid detect-warn: probe the hardware for capabilities and warn on drift
  #    from the committed profile. SBC_DETECT_CMD is a consumer-supplied remote
  #    command that echoes SBC_* KEY=VALUE lines for what it physically finds.
  if [[ -n "${SBC_DETECT_CMD:-}" ]]; then
    local detected_caps
    # shellcheck disable=SC2086
    detected_caps="$(ssh $ssh_opts "$target" "$SBC_DETECT_CMD" 2>/dev/null || true)"
    while IFS='=' read -r k v; do
      [[ "$k" == SBC_* ]] || continue
      local want="${!k:-}"
      if [[ -n "$want" && "$want" != "$v" ]]; then
        echo "==> WARNING: capability drift — hardware reports $k=$v but this deploy uses $k=$want. Re-commission the profile if the hardware changed." >&2
      fi
    done <<< "$detected_caps"
  fi

  # 4. Hand off to the standard deploy: it reads the identity off the board and
  #    builds/copies/activates the closure with the SBC_BOARD + SBC_* set above.
  cmd_deploy
}

# ---------------------------------------------------------------------------
# ssh — open a shell on the board using the deploy key. Host defaults to
# <hostName>.local (mDNS); override with a positional host/IP. Extra args after
# `--` are forwarded to ssh (e.g. a remote command).
# ---------------------------------------------------------------------------
cmd_ssh() {
  command -v ssh >/dev/null 2>&1 || die "'ssh' not found."
  key_paths "${POSITIONAL[0]:-${HOSTNAME_ATTR:-${NIXOS_ATTR:-$PROJECT}}}"
  [[ -f "$PRIV" ]] || die "deploy private key not found at $PRIV. Generate it with the .keys target (keys init) and image/deploy the board first."
  chmod 600 "$PRIV" 2>/dev/null || true

  local host target
  host="${POSITIONAL[0]:-}"
  # Default target: the identity if --hostname was given, else the config's baked
  # hostName (the nixos attr), else the project name.
  [[ -n "$host" ]] || host="${HOSTNAME_ATTR:-${NIXOS_ATTR:-$PROJECT}}.local"
  target="${DEPLOY_USER}@${host}"

  echo "==> ssh $target (deploy key: $PRIV)" >&2
  exec ssh -i "$PRIV" \
    -o IdentitiesOnly=yes \
    -o StrictHostKeyChecking=accept-new \
    "$target" \
    ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}
}

# ---------------------------------------------------------------------------
# seed_tailscale — bring the board up on the tailnet via `tailscale up --authkey`
# over the deploy SSH. Reuses the deploy key (like ssh/deploy) and reads the auth
# key from a gitignored secrets file (secrets/tailscale-authkey by default), so
# the key never lands in git or the nix store. Requires sbcDeploy.tailscale.enable
# in the deployed config (nix/modules/tailscale.nix). One-time: tailscaled
# persists its node key. Extra `tailscale up` flags go after a literal `--`.
# ---------------------------------------------------------------------------
cmd_seed_tailscale() {
  command -v ssh >/dev/null 2>&1 || die "'ssh' not found."
  key_paths "${POSITIONAL[0]:-${HOSTNAME_ATTR:-${NIXOS_ATTR:-$PROJECT}}}"
  [[ -f "$PRIV" ]] || die "deploy private key not found at $PRIV. Generate it with the .keys target (keys init) and image/deploy the board first."
  chmod 600 "$PRIV" 2>/dev/null || true

  # Resolve the auth key file: --authkey-file (absolute or repo-root-relative),
  # else secrets/tailscale-authkey next to the deploy key.
  local akf
  if [[ -n "$TS_AUTHKEY_FILE" ]]; then
    case "$TS_AUTHKEY_FILE" in
      /*) akf="$TS_AUTHKEY_FILE" ;;
      *)  akf="$(repo_root)/$TS_AUTHKEY_FILE" ;;
    esac
  else
    akf="$SECRETS/tailscale-authkey"
  fi
  local authkey authkey_src
  if [[ ! -f "$akf" && -z "$TS_AUTHKEY_FILE" && -n "${SBC_SECRET_TOOL:-}" ]]; then
    # No file present but a client secret tool is bound: fetch the auth key from it,
    # in memory only (never written to disk).
    authkey="$("$SBC_SECRET_TOOL" tailscale-authkey | tr -d '[:space:]')" \
      || die "secret tool ($SBC_SECRET_TOOL) failed to provide 'tailscale-authkey'"
    [[ -n "$authkey" ]] || die "secret tool returned an empty tailscale-authkey"
    authkey_src="secret tool"
  else
    [[ -f "$akf" ]] || die "tailscale auth key file not found at $akf. Put a reusable or ephemeral auth key there (https://login.tailscale.com/admin/settings/keys), pass --authkey-file <path>, or bind a secret_tool on the target. It stays out of git/the store (secrets/ is gitignored)."
    authkey="$(tr -d '[:space:]' < "$akf")"
    authkey_src="$akf"
  fi
  [[ -n "$authkey" ]] || die "tailscale auth key file $akf is empty."

  local host target
  host="${POSITIONAL[0]:-}"
  # Default target mirrors the ssh target: the identity if --hostname was given,
  # else the config's baked hostName (the nixos attr), else the project name.
  [[ -n "$host" ]] || host="${HOSTNAME_ATTR:-${NIXOS_ATTR:-$PROJECT}}.local"
  target="${DEPLOY_USER}@${host}"
  local ssh_opts=(-i "$PRIV" -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o ConnectTimeout=10)

  # Build the remote `tailscale up`; quote the key + any extra flags for the
  # remote shell. The node name defaults (on the device) to networking.hostName,
  # i.e. the board identity, so no --hostname is needed here.
  local up="tailscale up --authkey $(printf %q "$authkey")"
  local f
  for f in ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"}; do up="$up $(printf %q "$f")"; done

  echo "==> Seeding Tailscale on $target (auth key: $authkey_src)" >&2
  ssh "${ssh_opts[@]}" "$target" "$up" \
    || die "tailscale up failed on $target (is sbcDeploy.tailscale.enable set and deployed to the board with deploy_live?)"
  echo "==> tailscale status:" >&2
  ssh "${ssh_opts[@]}" "$target" "tailscale status" || true
  echo "done." >&2
}

# ---------------------------------------------------------------------------
# builder — start the sized-up linux-builder VM (macOS). Long-running; leave it
# up in its terminal. Needs the framework in-tree (--framework-subdir).
# ---------------------------------------------------------------------------
cmd_builder() {
  command -v nix >/dev/null 2>&1 || die "'nix' not found."
  [[ -n "$FRAMEWORK_SUBDIR" ]] || die "--framework-subdir not set; the linux-builder target needs sbc-deploy's nix/ in the source tree."
  local bflake; bflake="$(repo_root)/${FRAMEWORK_SUBDIR%/}/builder"
  [[ -f "$bflake/flake.nix" ]] || die "builder flake not found at $bflake."
  echo "==> Starting linux-builder VM from path:$bflake (leave running; 'shutdown now' in its console, or Ctrl-C, to stop)"
  exec nix run ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} "path:${bflake}#linux-builder"
}

# ---------------------------------------------------------------------------
# cache — start the harmonia binary cache (serves the local nix store). Long-
# running; leave it up while building. Needs the framework in-tree.
# ---------------------------------------------------------------------------
cmd_cache() {
  command -v nix >/dev/null 2>&1 || die "'nix' not found."
  [[ -n "$FRAMEWORK_SUBDIR" ]] || die "--framework-subdir not set; the cache target needs sbc-deploy's nix/ in the source tree."
  local cflake; cflake="$(repo_root)/${FRAMEWORK_SUBDIR%/}/cache"
  [[ -f "$cflake/flake.nix" ]] || die "cache flake not found at $cflake."
  echo "==> Starting harmonia binary cache from path:$cflake (leave running; Ctrl-C to stop)"
  exec nix run ${EXTRA_ARGS[@]+"${EXTRA_ARGS[@]}"} "path:${cflake}#cache"
}

# Unit tests source this file for its functions only (deploy/tests).
[[ "${SBC_DEPLOY_SOURCE_ONLY:-0}" == 1 ]] && return 0

# --- dispatch ---------------------------------------------------------------
# Snapshot the SBC_* flags the OPERATOR exported before anything below (or the
# profile restore in cmd_update) exports its own: only these count as an explicit
# capability change for the build-profile guard. launch.sh's own exports are
# board/tooling plumbing and never appear in a build profile.
OPERATOR_SBC_KEYS=" $(compgen -e | grep '^SBC_' | tr '\n' ' ')"
POSITIONAL=()
parse_common_flags "$@"

# --hostname sets the board's IDENTITY (networking.hostName, and thus — under the
# consumer's naming scheme — the tailscale name + AP SSID + any `rig` label). The
# flake reads $SBC_HOSTNAME_OVERRIDE at eval (--impure). Identity is meant to be
# set ONCE at commissioning (image_sd) and then persist: identity.nix records it
# to /var/lib/sbc/hostname on first boot, and cmd_deploy re-sources it from the
# board so a deploy_live reuses the committed identity instead of this flag (see
# cmd_deploy for the precedence). The nixosConfigurations attr that deploy/ssh
# build is a separate axis (--nixos-attr, baked by the target), never the identity.
if [[ -n "$HOSTNAME_ATTR" ]]; then
  echo "==> Hostname (identity): $HOSTNAME_ATTR"
  export SBC_HOSTNAME_OVERRIDE="$HOSTNAME_ATTR"
elif [[ "$SUBCMD" == "image" ]]; then
  # Commissioning without an identity: the card will boot as the flake's baked
  # hostName and commit THAT as its permanent identity. Almost never intended.
  echo "==> WARNING: building an image without --hostname; the card will commission itself as the flake's baked hostName. Pass --hostname <name> to give it a stable per-board identity." >&2
fi

# Super-lean base image: the flake reads $SBC_LEAN at eval (--impure). Exported
# for image/deploy; harmless for keys/ssh/builder (no nix eval of the image).
[[ -n "$LEAN" ]] && export SBC_LEAN=1

case "$SUBCMD" in
  keys)    cmd_keys ;;
  image)   cmd_image ;;
  deploy)  cmd_deploy ;;
  update)  cmd_update ;;
  ssh)     cmd_ssh ;;
  seed_tailscale) cmd_seed_tailscale ;;
  builder) cmd_builder ;;
  cache)   cmd_cache ;;
  ""|-h|--help)
    cat >&2 <<EOF
sbc-deploy: usage via the Bazel targets created by the sbc_application macro:
  bazel run //path:NAME.image_sd      -- [--device /dev/sdX] [--no-write] [--hostname <name>] [--builder <spec> | --cross] [--keep-builder]
  bazel run //path:NAME.image_sd_base -- [--device /dev/sdX] [--no-write] [--hostname <name>] [--builder <spec> | --cross] [--keep-builder]
  bazel run //path:NAME.deploy_live   -- <host-or-ip> [--hostname <name>] [--user root] [--builder <spec> | --cross] [--keep-builder]
  bazel run //path:NAME.update        -- <host-or-ip> [--user root]   # detect board + committed profile, then deploy
  bazel run //path:NAME.ssh           -- [host-or-ip] [--hostname <name>] [--user root] [-- <ssh args>]
  bazel run //path:NAME.seed_tailscale -- [host-or-ip] [--authkey-file <path>] [-- <tailscale up flags>]
  bazel run //path:NAME.keys          -- {init|ensure|rotate|path|pub}

On aarch64-darwin (Apple Silicon) an image can't be built natively. By DEFAULT
the build auto-manages a sized aarch64-linux builder VM: it boots one on demand
(only when something actually needs building — a fully-cached re-run touches no
builder), dispatches the build, copies the result into your local /nix/store,
and shuts the VM down afterwards. Fully zero-conf: no sudo, no /etc/nix changes
(it boots with its own key under ~/.config/sbc-deploy). --keep-builder leaves the
VM running for fast iteration. Alternatively pass --builder <spec> to use your
own aarch64-linux builder, or --cross to cross-compile locally (no builder, but
rebuilds from source; best on x86_64-linux). See the README.
EOF
    exit 2 ;;
  *) die "unknown subcommand '$SUBCMD' (expected image|deploy|update|ssh|seed_tailscale|keys|builder|cache)" ;;
esac
