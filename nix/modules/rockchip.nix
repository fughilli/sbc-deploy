# Rockchip (RK3588 / RK3588S, RK3399) board support: the counterpart of a
# nixos-raspberrypi board module for the "rockchip" family.
#
# Everything here is mainline: a stock nixpkgs kernel (the board's device tree is
# in-tree), mainline U-Boot built with the SoC's TF-A (and, on RK3588, Rockchip's
# rkbin DDR blob as TPL; RK3399 uses U-Boot's own open TPL), and extlinux
# (generic-extlinux-compatible) for the boot menu. No vendor BSP kernel, so the
# closure is the same one `deploy_live` can switch live.
#
# SD image layout (what the Rockchip boot ROM expects):
#   sector 64  (32 KiB)   u-boot-rockchip.bin  idbloader (TPL+SPL) then u-boot.itb
#   16 MiB                FIRMWARE partition (unused here; keeps clear of U-Boot)
#   then                  ext4 root with /boot/extlinux and the kernel/initrd/dtb
# U-Boot finds the root partition and boots it from extlinux. Boot order differs
# by SoC: the RK3588 ROM tries SD before eMMC (an SD image boots over an old eMMC
# install); the RK3399 ROM tries SPI, then eMMC, then SD, so a Rock Pi 4 boots the
# SD card only while its eMMC is blank (or erased). The same image `dd`s onto eMMC.
#
# Selected by the board name in `sbcRockchip.board` (set by mkSbcSystem from the
# board definition). Add a board by extending `boards` below with its U-Boot
# defconfig, SoC boot firmware, in-tree DTB, debug console and initrd modules.
{ config, lib, pkgs, modulesPath, ... }:
let
  cfg = config.sbcRockchip;

  # Each board names its U-Boot defconfig and the SoC's boot firmware (TF-A BL31,
  # plus a DDR-init TPL blob where mainline has no open one), its in-tree DTB, the
  # debug console, and the initrd modules for its SD/eMMC controllers.
  rk3588 = {
    bl31 = "${pkgs.armTrustedFirmwareRK3588}/bl31.elf";
    tpl = pkgs.rkbin.TPL_RK3588;     # rkbin DDR init (unfree, redistributable)
    unfree = [ "rkbin" ];
    initrdModules = [
      "dw_mmc_rockchip"      # microSD
      "sdhci_of_dwcmshc"     # eMMC
      "mmc_block"
      "phy_rockchip_naneng_combphy"
      "phy_rockchip_usbdp"
      "usbhid"
    ];
  };
  # RK3399: U-Boot's own open TPL (DDR init), so no rkbin. Its TF-A is still
  # flagged unfreeRedistributable in nixpkgs (it bundles a prebuilt PMU M0 blob).
  rk3399 = {
    bl31 = "${pkgs.armTrustedFirmwareRK3399}/bl31.elf";
    tpl = null;
    unfree = [ "arm-trusted-firmware-rk3399" ];
    initrdModules = [
      "dw_mmc_rockchip"      # microSD
      "sdhci_of_arasan"      # eMMC
      "phy_rockchip_emmc"
      "mmc_block"
      "usbhid"
    ];
  };

  boards = {
    # FriendlyElec NanoPi R6S: RK3588S, 8 GB LPDDR4X, 32 GB eMMC, microSD,
    # 2x 2.5GbE (RTL8125) + 1x GbE, 2x USB 3.0, debug UART on uart2.
    nanopi-r6s = rk3588 // {
      defconfig = "nanopi-r6s-rk3588s_defconfig";
      dtb = "rockchip/rk3588s-nanopi-r6s.dtb";
      console = "ttyS2,1500000n8";
    };

    # Radxa ROCK Pi 4A+ / 4B+ (OP1 = RK3399, on-board eMMC; board revs v1.7x).
    # One U-Boot (rock-pi-4-rk3399, whose own DT is the 4A's — the + boards are
    # identical below Linux); the kernel DTB differs: the B+ adds the AP6256
    # WiFi/BT on SDIO and a PoE header. Debug UART: uart2 on GPIO header pins
    # 8 (TX) / 10 (RX), 1500000 baud.
    rock-pi-4a-plus = rk3399 // {
      defconfig = "rock-pi-4-rk3399_defconfig";
      dtb = "rockchip/rk3399-rock-pi-4a-plus.dtb";
      console = "ttyS2,1500000n8";
    };
    rock-pi-4b-plus = rk3399 // {
      defconfig = "rock-pi-4-rk3399_defconfig";
      dtb = "rockchip/rk3399-rock-pi-4b-plus.dtb";
      console = "ttyS2,1500000n8";
    };
    # Radxa ROCK 4C+ (RK3399-T, 2x micro-HDMI): its own U-Boot defconfig.
    rock-4c-plus = rk3399 // {
      defconfig = "rock-4c-plus-rk3399_defconfig";
      dtb = "rockchip/rk3399-rock-4c-plus.dtb";
      console = "ttyS2,1500000n8";
    };
  };

  board = boards.${cfg.board} or (throw
    "sbc-deploy: unknown rockchip board '${cfg.board}' (known: ${lib.concatStringsSep ", " (lib.attrNames boards)})");

  uboot = pkgs.buildUBoot ({
    defconfig = board.defconfig;
    extraMeta.platforms = [ "aarch64-linux" ];
    BL31 = board.bl31;
    # binman packs idbloader (TPL+SPL) + u-boot.itb into this one file on both SoCs.
    filesToInstall = [ "u-boot-rockchip.bin" ];
  } // lib.optionalAttrs (board.tpl != null) {
    ROCKCHIP_TPL = board.tpl;
  });
in
{
  imports = [ (modulesPath + "/installer/sd-card/sd-image.nix") ];

  options.sbcRockchip.board = lib.mkOption {
    type = lib.types.str;
    default = "nanopi-r6s";
    description = "Rockchip board name (a key of `boards` in rockchip.nix).";
  };

  config = {
    nixpkgs.hostPlatform = lib.mkDefault "aarch64-linux";

    # Allow exactly this SoC's redistributable-but-unfree boot firmware (RK3588:
    # rkbin's DDR blob; RK3399: TF-A with its PMU blob) and nothing else.
    nixpkgs.config.allowUnfreePredicate = pkg: lib.elem (lib.getName pkg) board.unfree;

    # Mainline kernel; every board's DTB is in-tree (RK3588 since 6.9; the RK3399
    # Rock Pi 4 boards long before).
    boot.kernelPackages = pkgs.linuxPackages;
    boot.kernelParams = [ "console=${board.console}" "console=tty1" ];
    hardware.deviceTree = {
      enable = true;
      name = board.dtb;
    };

    boot.loader.grub.enable = false;
    boot.loader.generic-extlinux-compatible.enable = true;
    boot.initrd.availableKernelModules = board.initrdModules;

    # No Raspberry Pi wireless firmware to swap in: keep the generic blob (the
    # M.2 slot takes arbitrary Wi-Fi/NVMe cards). See sbc-base.nix.
    sbcDeploy.leanFirmware = lib.mkDefault false;

    sdImage = {
      imageBaseName = "${config.networking.hostName}-${cfg.board}";
      # Keep the FIRMWARE partition clear of U-Boot (idbloader + u-boot.itb run
      # to roughly 9 MiB from sector 64).
      firmwarePartitionOffset = 16;
      firmwareSize = 32;
      populateFirmwareCommands = "";
      populateRootCommands = ''
        mkdir -p ./files/boot
        ${config.boot.loader.generic-extlinux-compatible.populateCmd} \
          -c ${config.system.build.toplevel} -d ./files/boot
      '';
      postBuildCommands = ''
        dd if=${uboot}/u-boot-rockchip.bin of=$img seek=64 conv=notrunc
      '';
    };
  };
}
