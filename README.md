# sbc-deploy

A reusable **Bazel + Nix** framework for deploying packaged applications to
single-board computers (Raspberry Pi and friends) and amd64 mini PCs.

You declare your application(s) once; sbc-deploy builds a bootable **NixOS
SD-card image** (Raspberry Pi) or a **bootable install USB** (amd64 mini PC, see
["amd64 mini PCs"](#amd64-mini-pcs-x86_64)) with each app wired up as a hardened
systemd service, and gives you push-button
**image / live-deploy / key-management** targets. It was
extracted from the deploy tooling under `pi/` in
[`fughilli/splanc`](https://github.com/fughilli/splanc) so it can be reused
across projects, and will be vendored back into that repo once it's solid.

## How it's split

- **Nix half** (`nix/`) — a flake exposing `lib.mkSbcSystem` (build a Pi NixOS
  system + SD image from a board + hostname + your modules) and the reusable
  NixOS modules. Board support comes from
  [`nvmd/nixos-raspberrypi`](https://github.com/nvmd/nixos-raspberrypi).
- **Bazel half** (`deploy/`) — the `sbc_application` macro, which generates the
  runnable targets; they drive `nix` (build, `nix copy`, and activate over SSH).
  The targets run
  under a **hermetic, nixpkgs-vendored bash** (imported via `rules_nixpkgs`), so
  the tool never depends on the host's system bash — which on macOS is the
  ancient 3.2. (Building a target therefore realizes that bash from Nix; since
  `nix` is required to do anything useful anyway, this costs nothing extra.)

## Using it in your project

**1. Add the Bazel dependency** (`MODULE.bazel`):

```starlark
bazel_dep(name = "sbc_deploy", version = "0.0.0")
git_override(
    module_name = "sbc_deploy",
    remote = "https://github.com/fughilli/sbc-deploy.git",
    commit = "…",
)
```

**2. Declare your app in a NixOS module** (`nix/myapp.nix`), using the generic
`services.sbcApps` option:

```nix
{ pkgs, ... }:
{
  services.sbcApps.web = {
    description = "My web server";
    package = pkgs.myWebServer;   # your derivation
    exec = "bin/web";             # argv, relative to the package
    ports = [ 80 ];               # opened in the firewall
    bindPrivilegedPorts = true;   # CAP_NET_BIND_SERVICE for :80
    stateDirectory = "web";       # -> /var/lib/web
  };
}
```

**3. Wire the flake** (`nix/flake.nix`) with `mkSbcProject`. It splits your
config into `appModules` (the application, in the full image only) and
`systemModules` (networking/hardware, baked into both images so the base image
is reachable), and returns the outputs for all three modes:

```nix
{
  inputs.sbc-deploy.url = "github:fughilli/sbc-deploy?dir=nix";
  outputs = { self, sbc-deploy, ... }:
    sbc-deploy.lib.mkSbcProject {
      hostName = "myboard";
      board = "raspberry-pi-5";               # or "raspberry-pi-4"
      appModules = [ ./myapp.nix ];           # your application
      systemModules = [ ./network.nix         # wifi etc. (both images)
                        sbc-deploy.nixosModules.spi ];  # opt-in hardware
    };
}
```

**4. Wire the Bazel targets** (`BUILD.bazel`):

```starlark
load("@sbc_deploy//deploy:defs.bzl", "sbc_application")

sbc_application(
    name = "myboard",
    flake = "path/to/nix",   # workspace-relative dir holding flake.nix
    hostname = "myboard",
    # If sbc-deploy's own nix/ lives in this repo (in-repo or vendored in-tree),
    # point at it — the targets then build against that in-tree framework via
    # --override-input, so Bazel is the single version pin (no `nix flake
    # update`). Omit for external bazel_dep consumers, who pin via their flake.
    # framework = "third_party/sbc-deploy/nix",
)
```

Once `framework` is set, the deploy targets are fully self-contained: they inject
that framework into every build (image and deploy), so bumping the framework is
a single Bazel pin — you never run `nix flake update` for it.

## Deployment modes

`sbc_application` generates a target per mode (plus `keys`):

```sh
# Generate the deploy SSH key pair (idempotent, once per project).
bazel run //path:myboard.keys          -- init

# Mode 1 — full system image: minimal system + your bundled application.
bazel run //path:myboard.image_sd      -- --no-write          # build + print path
bazel run //path:myboard.image_sd      -- --device /dev/sdX   # build + flash

# Mode 2 — base system image only: networking/hardware config, no application.
# Flash this once to provision a board, then push apps to it with deploy_live.
bazel run //path:myboard.image_sd_base -- --device /dev/sdX

# Mode 3 — push the application (and any required system deps) to a running
# board in place: build the closure, nix-copy it over, switch-to-configuration.
bazel run //path:myboard.deploy_live   -- myboard.local

# Convenience — ssh in with the deploy key (defaults to <hostname>.local):
bazel run //path:myboard.ssh                            # -> root@myboard.local
bazel run //path:myboard.ssh -- 192.168.1.42           # explicit host/IP
bazel run //path:myboard.ssh -- -- systemctl status sbc-web   # run a remote command
```

| Mode | Target | What it deploys |
| ---- | ------ | --------------- |
| 1 | `image_sd` | Full SD image — base system **+** bundled app |
| 2 | `image_sd_base` | SD image of the base system only (networking) |
| 3 | `deploy_live` | App + its system deps onto a running board, no reflash |

Anything after a `--` is forwarded verbatim to the underlying `nix build`
(e.g. `-- -- --dry-run`, `--builder …`, or `--override-input` for local dev).

### Capability flags survive `update` (the build profile)

Consumers often toggle hardware capabilities with `SBC_*` env flags their flake
reads at (impure) eval, e.g. `SBC_AP_DONGLE=1 bazel run …deploy_live`. To keep a
board's flags across redeploys, have its config record them in the closure:

```nix
# KEY=VALUE lines, normalized so that exporting them reproduces the build.
environment.etc."sbc/build-profile".text = ''
  SBC_AP_DONGLE=${if apDongle then "1" else "0"}
'';
```

Then, on every `deploy_live` / `update`:

- **update restores** each flag from the operator's env, else the committed
  `/var/lib/sbc/profile`, else the running system's `/etc/sbc/build-profile`.
  For boards deployed before the record existed, the optional
  `running_caps_cmd` attr infers the flags from the running config (same output
  format); a flag adopted that way is reported with a loud warning. A committed
  profile that contradicts the running system is refused (one of them is stale).
- **a pre-switch guard** compares the new closure's record with the running
  system's and refuses (nothing copied or activated) when a flag would change
  and the operator did not export it. Flags only one side records are ignored.
- **after the switch**, the record is merged into `/var/lib/sbc/profile`.

`SBC_SKIP_PROFILE_CHECK=1` bypasses the refusals. Consumers that record nothing
keep the old behaviour. Tests: `bazel test //deploy/tests:all`.

### Flashing the SD card

Pass `--device` to write the built image to a card. The target handles both
Linux and macOS, decompresses the `.img.zst` on the fly (bundled `zstd`), shows
a progress bar / ETA (bundled `pv`), and asks you to re-type the device path to
confirm before overwriting.

```sh
# Linux — find the card (e.g. /dev/sdX), then:
lsblk
bazel run //path:myboard.image_sd -- --device /dev/sdX

# macOS — find the disk id, then pass /dev/diskN (it uses the raw node + diskutil
# to unmount/eject):
diskutil list
bazel run //path:myboard.image_sd -- --device /dev/disk4
```

The write runs under `sudo` (you'll be prompted). Double-check the device — this
overwrites the whole disk. On macOS the first build/flash pulls `zstd` from the
cache (tiny).

## Rockchip boards (NanoPi R6S, Radxa ROCK Pi 4)

The **`rockchip`** family targets Rockchip RK3588-class boards with a stock
nixpkgs kernel and mainline U-Boot (no vendor BSP). The first board is the
FriendlyElec **NanoPi R6S** (RK3588S, 2x USB 3.0, 3x Ethernet):

```python
sbc_application(
    name = "myboard",
    board = "@sbc_deploy//deploy/boards:nanopi-r6s",   # family = "rockchip"
    ...
)
```

The targets are the same as for a Pi: `image_sd` / `image_sd_base` build a
microSD image (U-Boot `u-boot-rockchip.bin` written at sector 64, an extlinux
boot menu, ext4 root), and `deploy_live` / `update` / `ssh` work as usual. The
boot ROM tries the SD card before the on-board eMMC, so the card boots without
touching the eMMC; to run from eMMC, boot the SD image once and `dd` it across.
The board is identified at deploy time from `/proc/device-tree/model`
("FriendlyElec NanoPi R6S"), and a Pi closure is refused for it (and vice versa).

Notes:
- The same aarch64-linux builder as the Pi serves it. `--cross` is not wired up
  for this family.
- The R6S has no video output, so the console is the debug UART: uart2 at
  1500000 baud on the 3-pin header.
- Boot firmware that nixpkgs flags unfree-redistributable (RK3588: rkbin's DDR
  blob; RK3399: TF-A) is allowed per board in `rockchip.nix`, nothing else.
- Add another RK3588 board by extending `boards` in `nix/modules/rockchip.nix`
  (U-Boot defconfig, in-tree DTB, console) and adding an `sbc_board` target.
- Status (R6S): the images evaluate; building and booting on hardware is the next step.

### Radxa ROCK Pi 4A+ / 4B+ / ROCK 4C+ (RK3399)

`@sbc_deploy//deploy/boards:rock-pi-4a-plus`, `:rock-pi-4b-plus` and
`:rock-4c-plus`. RK3399 needs no rkbin: U-Boot does DDR init with its own TPL.
Its TF-A is allowed as unfree-redistributable (nixpkgs flags its bundled PMU
blob). The 4A+ and 4B+ share U-Boot (`rock-pi-4-rk3399`) and differ only in the
kernel DTB: the B+ adds AP6256 WiFi/BT and a PoE header,
so a board with no WiFi module fitted is an A+. The deploy guard reads the model
("Radxa ROCK Pi 4A+", "Radxa ROCK Pi 4B+", "Radxa ROCK 4C+").

Boot media: the RK3399 boot ROM tries SPI, then **eMMC, then SD**, so the SD
image boots only while the on-board eMMC is blank. To install on eMMC, boot the SD
card and `dd` the image onto `/dev/mmcblk*` (the eMMC), or write it over USB in
maskrom mode with `rkdeveloptool` (the OTG port is the upper USB 3.0 Type-A port).
Debug console: uart2 on GPIO header pins 8 (TX) / 10 (RX), 1500000 baud.

Status: the ROCK Pi 4A+ (v1.73) is built and booted on hardware from microSD over
a blank eMMC: mainline U-Boot 2025.01, kernel 6.12, DT model "Radxa ROCK Pi 4A+",
Ethernet, USB 3, eMMC and the DesignWare watchdog all up. The 4B+ and 4C+ build
the same way but are untested on hardware.

## amd64 mini PCs (x86_64)

Besides the Raspberry Pi, sbc-deploy can target a generic **amd64 mini PC**
(Intel N100/N305 and the like; UEFI + systemd-boot). Instead of an SD image you
flash and slot in, it builds a **bootable install USB** that installs the system
onto the box's internal disk.

Pick the amd64 board family — that's the only change:

```python
sbc_application(
    name = "mybox",
    flake = "path/to/nix",
    hostname = "mybox",
    board = "@sbc_deploy//deploy/boards:amd64-generic",   # x86_64 family
    framework = "nix",
)
```

and set `family = "x86_64"` on the Nix side (or rely on the board attr, which
flows in via `$SBC_BOARD_FAMILY`):

```nix
outputs = { self, sbc-deploy, ... }:
  sbc-deploy.lib.mkSbcProject {
    hostName = "mybox";
    family = "x86_64";
    appModules = [ ./app.nix ];
    systemModules = [ ./network.nix ];
  };
```

The image targets are `image_installer` / `image_installer_base` (the amd64
analogues of `image_sd` / `image_sd_base`); `deploy_live` / `update` / `ssh` /
`keys` are identical to the Pi path.

```sh
# Build the install USB, then write it to a USB stick:
bazel run //path:mybox.image_installer -- --no-write          # build + print path
lsblk                                                          # find the stick
bazel run //path:mybox.image_installer -- --device /dev/sdX   # build + write
```

**Installing:** boot the mini PC from the USB. A minimal curses installer runs on
the console — it lists the machine's disks, lets you pick the target, shows the
partition layout (a 512 MiB vfat ESP + an ext4 root), and asks you to confirm the
**ERASE** before it touches anything. It then installs the fully-baked system and
reboots. The whole target closure is embedded in the ISO, so **installation needs
no network** on the box. Afterwards the box is reachable at `<hostname>.local` and
takes live redeploys (`deploy_live`) exactly like a Pi.

> On Apple Silicon the build auto-manages an **x86_64-linux** builder VM the same
> way the Pi path manages an aarch64-linux one: it boots `linux-builder-x86` (a
> QEMU x86 guest) on demand and tears it down after. The x86 guest is served from
> cache.nixos.org, and the heavy userland substitutes prebuilt as x86_64 — only a
> handful of trivial per-config derivations actually run on the VM — so despite
> being un-accelerated (QEMU TCG) it's fine for image builds. First boot of the
> x86 VM is slow; the tooling waits up to 5 min for it. If your mini PC's storage
> controller isn't covered by the default initrd module set, extend
> `boot.initrd.availableKernelModules` in `nix/modules/x86-target.nix`.

See [`examples/hello-amd64`](examples/hello-amd64) for a complete, runnable
consumer.

### `--hostname`: per-board identity (every mode)

A board's `networking.hostName` is baked in from the flake's `hostName`. To use
one config on more than one board, override it per-build with `--hostname` — the
**same flag in every mode** (image, deploy_live, ssh), no flake edit needed:

```sh
bazel run //path:myboard.image_sd    -- --hostname myboard-2 --device /dev/sdX
bazel run //path:myboard.deploy_live -- --hostname myboard-2 192.168.1.20
bazel run //path:myboard.ssh         -- --hostname myboard-2
```

Nix reads `$SBC_HOSTNAME_OVERRIDE` at eval (`--impure`); the flag sets it. It also
becomes the board's mDNS name (`<name>.local`). `--hostname` is orthogonal to
*which* config a target builds: the **target** picks that (full image vs base
image vs live switch), so the two concerns never collide. (`--hostname` used to
select the `nixosConfigurations` attr for `deploy_live`/`ssh` — that attr is now a
separate, target-baked `--nixos-attr`.)

## SSH deploy key

The deploy flow owns one ed25519 key pair (see `keys` above):

- **public half** → baked into the image's root `authorized_keys` at build time
  (read at Nix eval from `$SBC_DEPLOY_PUBKEY_FILE`, which the targets export
  after generating the key), so a freshly imaged board trusts the deploy key on
  first boot — passwordless.
- **private half** → stays on the operator's machine, used by `deploy_live`.

A board can have a key pair of its own: `secrets/deploy_key.<host>` and `.pub`, where
`<host>` is the name you deploy to without its domain. `deploy`, `update`, `ssh` and
`seed_tailscale` then use it for that board, and a deploy makes it the only key the
board's config trusts. Let the board accept the new key before you put the files there.

Keys live in a gitignored `secrets/` dir alongside your flake (override with
`SBC_DEPLOY_KEY_DIR`). The private key is **never** committed and never enters
the Nix store (it lives outside the flake root; only the public half is read).
There is no password fallback — lose the private key and you re-image.

## What `mkSbcSystem` includes by default

- `sbc-base` — avahi/mDNS (`<hostName>.local`), firewall (SSH + mDNS; app ports
  added per-app), NetworkManager for field Wi-Fi. AP-mode is left as a
  documented seam.
- `ssh-deploy` — key-only sshd, deploy key trust, remote-rebuild toolchain.
- `app-service` — the `services.sbcApps.<name>` systemd generator (hardened
  units, dedicated service user, runtime/state dirs, firewall openings).
- `wifi` — optional auto-connect: inline `sbcDeploy.wifi.networks`, a declarative
  `wifi_config_file` (YAML), or env vars; see "WiFi auto-connect" below.

Opt-in extras (add to `modules`): `sbc-deploy.nixosModules.spi` (hardware SPI +
`spi`/`gpio` groups + udev, for SK9822/APA102-style peripherals).

## WiFi auto-connect

For a headless board, declare one or more networks and it joins on boot (one
NetworkManager profile each, `wifi.nix` — always on, inert until you add a
network). When several are in range, the highest priority wins. In any module
of your config:

```nix
{
  sbcDeploy.wifi.networks = [
    { ssid = "Home Wi-Fi";    psk = "hunter2";   priority = 100; }
    { ssid = "Phone Hotspot"; psk = "swordfish"; priority = 10; }
    { ssid = "GuestOpen"; }   # open network (no psk)
    # { ssid = "Hidden"; psk = "…"; hidden = true; }
  ];
}
```

`priority` maps to NetworkManager's `autoconnect-priority` (higher = preferred).
Omit it and networks fall back to **list order** — earlier entries win.

### As a declarative YAML file

Instead of inline Nix, point the `sbc_application` macro at a single YAML file
(`wifi_config_file`) — a list of networks, converted to JSON in the Bazel graph
and baked in (no manual nix step, nothing to keep in sync):

```starlark
sbc_application(
    name = "myboard",
    flake = "path/to/nix",
    framework = "nix",
    wifi_config_file = "wifi.yaml",   # a label in this package
)
```

```yaml
# wifi.yaml — most-preferred first, or set an explicit `priority`.
- ssid: Home Wi-Fi
  psk: hunter2
  priority: 100
- ssid: Phone Hotspot
  psk: swordfish
- ssid: GuestOpen          # open network — omit psk
# - { ssid: Hidden, psk: "…", hidden: true }
```

File networks merge with any inline `sbcDeploy.wifi.networks`. Keep a real
`wifi.yaml` out of git (e.g. `.gitignore` it) if it holds live passphrases.

### Without committing a passphrase

A single network can come from build-time env vars — the image/deploy targets
build `--impure`, so exported vars reach eval (added at lowest priority):

```sh
export SBC_WIFI_SSID="Home Wi-Fi" SBC_WIFI_PSK="hunter2"
bazel run //path:myboard.image_sd -- --no-write
```

> **Security:** the passphrase is written into the NixOS closure, which lives in
> the world-readable `/nix/store` on the device and in the image. Fine for a
> home/lab network on a hobby board; for real secret hygiene use NetworkManager's
> `ensureProfiles.environmentFiles` with a `$VAR` placeholder and provision the
> env file on the device out of band.

### Seeding networks at runtime (no rebuild)

The networks above are the **baked** layer: declared in the config, written to
ephemeral `/run/NetworkManager/system-connections`, regenerated every boot. You
can also **seed** networks onto a running board — a persistent layer in
`/etc/NetworkManager/system-connections` that `switch-to-configuration` never
touches, so a redeploy can't clobber it. Provisioned out of band, never in git or
the store:

```sh
# add one, or a batch from a wifi.yaml-schema file:
deploy/scripts/seed_wifi.sh --host myboard.local --ssh-key secrets/deploy_key \
    --ssid CoffeeShop --psk latte12345 --priority 25
deploy/scripts/seed_wifi.sh --host myboard.local --ssh-key secrets/deploy_key \
    --file secrets/wifi-seed.yaml
deploy/scripts/seed_wifi.sh --host myboard.local --list
deploy/scripts/seed_wifi.sh --host myboard.local --remove CoffeeShop
```

Baked + seeded compose by `priority`. Keep at least one reliable network baked so
the board is always reachable even with an empty `/etc`.

## Tailscale

Opt a board onto your tailnet — reach it from anywhere, no LAN/mDNS needed.
`tailscaled` is baked into the image; the auth key is provisioned out of band
(never in git or the store). Enable the module in a `systemModule`:

```nix
sbcDeploy.tailscale.enable = true;   # optionally: ssh = true; authKeyFile = "/var/lib/sbc/tailscale.authkey";
```

then drop a Tailscale auth key (reusable or ephemeral, from
<https://login.tailscale.com/admin/settings/keys>) into
`secrets/tailscale-authkey` — it lives next to the deploy key and is gitignored,
so it never enters git or the store — and, once the board is up, run the
`seed_tailscale` target. It reuses the deploy key and reads that file, then runs
`tailscale up` over SSH:

```sh
bazel run //path:myboard.seed_tailscale                       # host defaults to <hostname>.local
bazel run //path:myboard.seed_tailscale -- 192.168.1.42       # explicit host/IP
bazel run //path:myboard.seed_tailscale -- -- --ssh --advertise-tags=tag:sbc   # extra `tailscale up` flags
# custom key path: bazel run //path:myboard.seed_tailscale -- --authkey-file secrets/other.key
```

The node joins as its hostname (the board identity, e.g. `myboard`). `tailscaled`
persists its node key under `/var/lib/tailscale`, so it's a one-time step —
membership survives reboots and redeploys. Prefer fully declarative? Set
`authKeyFile` to a device path and drop the key there; tailscaled connects on
boot. `tailscale0` is a trusted firewall interface, so the board's SSH/app ports
are reachable over the tailnet without opening them to the LAN.

## Requirements

- `bazel`/`bazelisk` (pinned 7.7.1) — for the targets.
- `nix` with flakes — required in all cases: building any deploy target realizes
  the hermetic bash from Nix, and the targets drive `nix` to build an image or
  to build/copy/activate a system for deploy. `ssh` for deploy/ssh targets.
- A way to produce `aarch64-linux` outputs, with enough RAM/disk to compile the
  RPi kernel when it isn't cache-served. On an `aarch64-linux` host this is just
  the host itself. On macOS or `x86_64-linux`, either dispatch to a native
  `aarch64-linux` builder (cache-served, fast) or cross-compile on the host with
  `--cross` (no builder, but rebuilds from source) — see below.

## Building on Apple Silicon (aarch64-darwin)

An SD image is a tree of `aarch64-linux` derivations, and Linux binaries can't
execute on macOS — so a Mac cannot build them locally. You'll see:

```
error: a 'aarch64-linux' with features {} is required to build '…', but I am a 'aarch64-darwin'
```

**The default just works — no flags, no config.** On macOS the build targets
*auto-manage* a sized `aarch64-linux` builder VM for you:

```sh
bazel run //examples/hello-sbc:hello.image_sd -- --no-write
```

On demand it boots the VM (only when something actually needs building — a
fully-cached re-run touches no builder at all), dispatches the build, copies the
result into your local `/nix/store`, and shuts the VM down afterwards. It's
fully zero-conf: **no `sudo`, no `/etc/nix` changes**. It boots the packaged
`darwin.linux-builder` with its own SSH key under `~/.config/sbc-deploy` (which
lets it skip the credential-sync step that would otherwise need root), and
dispatches with an inline `--builders` spec — so you only need to be a Nix
trusted user (the default on a Determinate install). Add `--keep-builder`
(or `SBC_KEEP_BUILDER=1`) to leave the VM running for fast iteration.

This works for **external `bazel_dep` consumers too**, not just this repo's own
examples: the `sbc_application` macro ships the builder flake (`//nix/builder`,
with its own committed lock) in each generated target's runfiles, so the
auto-managed VM is realised from the **Bazel-pinned** framework — no
`--framework-subdir` and no vendored copy. (The manual `//:linux_builder` /
`//:cache` targets and the `--override-input` framework pin still require
sbc-deploy's `nix/` in your source tree.)

The VM's disk is **ephemeral by default** — it's scratch (your local
`/nix/store` holds the real results), and a qcow2 accumulates the whole
substituted closure (10–20 GB) without shrinking on GC, so it's deleted when the
managed VM stops. To keep it — trading disk for faster cold builds, since the
builder's store then persists — set `SBC_BUILDER_DISK=/path/to/builder.qcow2`
(point it at a roomy volume); `--keep-builder` likewise keeps it while the VM
stays up.

Because it's a *native* `aarch64-linux` builder, almost the entire closure comes
from the binary caches as substitutes — only the config-specific derivations are
actually built, and those are GC-rooted (see [below](#genuinely-cached-re-runs)),
so an unchanged re-run rebuilds nothing and needs no builder.

The rest of this section covers the manual alternatives, for when you want to run
your own builder, use a remote box, or cross-compile. The trade-off:

- **Dispatch to a native `aarch64-linux` builder** (the auto-managed default, or
  Options A/B below) — same CPU arch, so full speed with **full binary-cache
  hits**.
- **Cross-compile locally** (Option C) — no builder at all, but the binary caches
  only hold *native* `aarch64-linux`, so a cross build gets **no cache hits and
  rebuilds the world from source** (including the RPi kernel). Slowest first
  build, and it does **not** work on macOS for a full system (some build steps,
  e.g. NetworkManager's introspection, must *run* Linux binaries) — use it on an
  `x86_64-linux` host.

**Option A — local Linux builder VM.** A NixOS VM that registers as an
`aarch64-linux` builder. Do the one-time config once, then start a VM.

1. One-time Nix config. On plain Nix, add to `/etc/nix/nix.conf`; on Determinate
   Nix, add to `/etc/nix/nix.custom.conf`:

   ```
   extra-trusted-users = <your-username>
   builders = ssh-ng://builder@linux-builder aarch64-linux /etc/nix/builder_ed25519 4 - kvm,benchmark,big-parallel - c3NoLWVkMjU1MTkgQUFBQUMzTnphQzFsWkRJMU5URTVBQUFBSUpCV2N4Yi9CbGFxdDFhdU90RStGOFFVV3JVb3RpQzVxQkorVXVFV2RWQ2Igcm9vdEBuaXhvcwo=
   builders-use-substitutes = true
   ```

   The 8 space-separated `builders` fields are: URI · system · ssh-key ·
   maxjobs · speed · **supported-features** · mandatory-features · base64 host
   key. The `big-parallel` feature is required — the RPi kernel derivation
   demands it, and Nix's scheduler reads this line (not the VM) to decide what to
   dispatch, so it must be declared here.

   And an SSH alias at `/etc/ssh/ssh_config.d/100-linux-builder.conf`:

   ```
   Host linux-builder
     Hostname localhost
     HostKeyAlias linux-builder
     Port 31022
   ```

   Then restart the daemon: `sudo launchctl kickstart -k system/org.nixos.nix-daemon`
   (if that label is absent, find it with `sudo launchctl list | grep -i nix`).

2. Start a builder in a spare terminal and leave it running (it prompts for
   `sudo` once to install the SSH key). The stock VM ships with only **3 GB RAM /
   20 GB disk** and OOMs on the RPi kernel — so bump it. Two ways:

   - **Quickest — resize the stock VM at runtime.** RAM/cores are passed via
     `$QEMU_OPTS`, so no rebuild and it stays 100% cache-served:

     ```sh
     QEMU_OPTS="-m 8192 -smp 6" nix run nixpkgs#darwin.linux-builder
     ```

     (Disk stays 20 GB — usually enough. If a build hits "No space left on
     device", use the flake below for a 60 GB disk.)

   - **Bigger, persistent size — this repo's flake** (8 GB RAM / 60 GB disk / 6
     cores). It `.override`s the *packaged* builder, so the guest closure is
     identical to stock and comes straight from the cache — no bootstrap.
     In-repo (or vendored in-tree), just run the Bazel target:

     ```sh
     bazel run //:linux_builder
     ```

     Standalone (framework not in your tree), run the flake directly — quote the
     URL, since `?`/`#` are shell metacharacters (fish/zsh):

     ```sh
     nix run 'github:fughilli/sbc-deploy?dir=nix/builder#linux-builder'
     ```

3. Build — the targets now work with **no `--builder` flag** (Nix routes the
   `aarch64-linux` builds to the VM):

   ```sh
   bazel run //examples/hello-sbc:hello.image_sd -- --no-write
   ```

> **Don't hand-roll the VM with a fresh `nixosSystem`.** That stamps the nixpkgs
> rev into a *different*, uncached system derivation, which then needs an
> `aarch64-linux` builder to realize — the very builder you're creating (a
> bootstrap deadlock). Overriding the packaged `darwin.linux-builder` (what the
> flake does) keeps the cached guest. If you *do* run `nix-darwin`, its
> `nix.linux-builder.enable = true` module is the cleanest managed equivalent.

**Option B — a remote `aarch64-linux` box** (a spare Linux server, another Pi,
etc.). Point a target at it with `--builder`, which takes a Nix `--builders`
spec — `ssh-ng://<user>@<host> <system> <ssh-key> <maxjobs> <speed> <features>`:

```sh
bazel run //examples/hello-sbc:hello.image_sd -- --no-write \
    --builder 'ssh-ng://you@linux-box aarch64-linux ~/.ssh/id_ed25519 8 1 big-parallel'
```

`--builder` forces all builds remote (`--max-jobs 0`) while both ends still
substitute from the binary cache. The host must be reachable over SSH, in your
`known_hosts`, and a Nix trusted user. Set `SBC_NIX_BUILDERS` to that spec to
make it the default without the flag; pass `--builder` more than once for
several builders.

**Kernel note:** the pinned Raspberry Pi kernel isn't in the binary cache for
this rev, so the builder compiles it once — give it ≥8 GB RAM and ~25 GB free.

For `deploy_live`, the same `--builder` applies; alternatively add
`-- --build-host <pi>` to build directly on the target board.

**Option C — cross-compile locally, no builder.** Build the `aarch64-linux`
closure right on the host (macOS *or* `x86_64-linux`) with a Nix cross toolchain.
The board module fixes the system's `hostPlatform` to `aarch64-linux`; passing
`--cross` pins `nixpkgs.buildPlatform` to your host, which flips nixpkgs into
cross-compilation so the host realizes the closure itself:

```sh
bazel run //examples/hello-sbc:hello.image_sd -- --no-write --cross
```

No VM, no remote box, no one-time Nix config. The catch is caching: the binary
caches only have *native* `aarch64-linux`, so the cross build gets **no cache
hits and rebuilds from source** — including the RPi kernel. Give the host ample
RAM and disk (≥8 GB / ~25 GB free) and expect a long first build; subsequent
builds reuse your local store. `--cross` and `--builder` are mutually exclusive
(they're the two alternatives). It applies to `deploy_live` the same way, and
you can set `SBC_CROSS=1` to make it the default without the flag.

At the library level the same switch is `mkSbcProject { …; buildPlatform =
"aarch64-darwin"; }` (or `mkSbcSystem`), for consumers assembling a system
directly; `null` (the default) defers to the `--cross` / `SBC_CROSS` env seam.

### Genuinely cached re-runs

Re-running a build you've already done should rebuild nothing and not touch the
builder. The config-specific derivations (the image, your app,
`root-authorized_keys`, the systemd/NetworkManager units) are in *no* binary
cache, so if they aren't kept locally, each re-run rebuilds them on the builder.
The image targets therefore keep a **GC root** (`--out-link` under a gitignored
`.sbc-build/`), which pins the whole closure so Nix garbage collection (which
runs aggressively on Determinate) can't reap it. Result: after the first build,
an unchanged re-run finishes in seconds, entirely from your local store, with the
builder shut down. (The auto-managed backend also runs a quick `--dry-run` first
and only boots the VM if something genuinely needs building.)

### Persisting the build cache (so you can stop the builder)

The builder VM's store already survives a **stop/restart** (it's on the
persistent qcow2, not tmpfs) — `shutdown now` in its console when idle, restart
with `bazel run //:linux_builder`, and the compiled kernel is still there. You
only lose it if you *delete/recreate* the qcow2.

To also survive recreating the VM — and to make the cache a real, restartable
service — run a **binary cache** on the Mac that serves its (persistent) nix
store:

```sh
bazel run //:cache        # harmonia; leave it running. Ctrl-C to stop, re-run to restart.
```

On first run it generates a signing key under `~/.config/sbc-deploy/` and prints
the **public key**. Add that key and the cache URL to your Nix config
(`/etc/nix/nix.custom.conf` on Determinate, else `/etc/nix/nix.conf`), then
restart the daemon:

```
extra-substituters = http://localhost:5000
extra-trusted-public-keys = sbc-deploy-cache-1:AAAA…   # the printed key
```

How it helps: the cache serves the Mac store, and **build artifacts land in the
Mac store whenever the Mac realizes them** — in particular `deploy_live` builds
the system closure (which contains the kernel), so after one deploy the kernel
is cached. A freshly recreated builder then gets the kernel from the Mac
(copied as a build input, or substituted from the cache) instead of recompiling.

To let the builder VM substitute over HTTP directly, add
`extra-substituters = http://10.0.2.2:5000` (the QEMU host gateway) to the
*builder's* nix config — but note that changing the builder's guest config makes
it miss the cached VM image (a one-time rebuild); the copy-as-input path above
needs no builder change.

## Verification status

Verified in the sbc-deploy dev container (aarch64, Determinate Nix 3.21.8,
Bazel 7.7.1), 2026-07-30:

- **Bazel**: `bazel build //...` and `bazel query //...` clean; the
  `sbc_deploy` macro generates the three targets; `keys init/pub/path` run for
  real and write an ed25519 pair into the example's gitignored `secrets/`
  (confirmed absent from `git status` / `git check-ignore`).
- **Nix (framework)**: `nix flake metadata` on `nix/` resolves and the checked-in
  `flake.lock` is valid — all inputs (`nixpkgs 25.05`, `nixos-raspberrypi
  v1.20260517.0` + transitive `argononed`/`flake-compat`/`nixos-images`) lock
  cleanly.
- **Nix (example)**: the `hello-sbc` example locks against the framework and
  **begins evaluating** the full Pi NixOS system (`…config.system.build.sdImage`)
  with no expression errors, then **OOM-kills** during the `nixpkgs` fetch — the
  container has ~3.8 GB RAM, and a full `nixos-raspberrypi` eval needs more. This
  is a host-resource ceiling, not a code defect (the upstream `splanc` module
  documents the same limit; it evaluated and built to the kernel-compile step on
  an 8 GB aarch64 host).

**Not yet verified** (needs a bigger builder and/or real hardware): a complete
image build end-to-end, flashing, first boot on a real Pi, and a live
`deploy_live` switch. See `examples/hello-sbc/` for a runnable starting point.

## Layout

```text
sbc-deploy/
  MODULE.bazel                 # Bazel module (rules_shell only)
  deploy/
    defs.bzl                   # sbc_application macro (public API)
    scripts/launch.sh          # runfiles launcher: exec nix bash on the script
    scripts/sbc_deploy.sh      # generic image/deploy/keys entrypoint
  nix/
    flake.nix                  # lib.mkSbcProject / mkSbcSystem + nixosModules.*
    flake.lock                 # pinned inputs
    builder/flake.nix          # sized-up linux-builder VM for macOS hosts
    cache/flake.nix            # restartable harmonia binary cache (//:cache)
    modules/
      sbc-base.nix             # networking / mDNS / firewall
      ssh-deploy.nix           # sshd + deploy-key trust
      app-service.nix          # services.sbcApps.<name> systemd generator
      wifi.nix                 # sbcDeploy.wifi auto-connect (multi-network)
      spi.nix                  # opt-in hardware SPI
  examples/hello-sbc/          # runnable consumer (app + network + 3 modes)
```
