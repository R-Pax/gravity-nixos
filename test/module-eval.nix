# Evaluates the platform module against the nixpkgs and Firn revisions pinned
# in flake.lock and asserts the facts that must hold for every consumer. Run
# it through test/evaluate.sh; the flake cannot do this itself because it only
# sees git-tracked files and the kernel assets are deliberately gitignored.
{
  nixpkgsPath,
  firnPath,
}:
let
  lib = import (nixpkgsPath + "/lib");

  # Mirror the overlay the flake wrapper applies, so the test covers the
  # exact path a consumer takes.
  gravityOverlay = final: prev: {
    mesa = final.callPackage (firnPath + "/pkgs/mesa") {
      mesa = prev.mesa;
    };
  };

  eval = import (nixpkgsPath + "/nixos/lib/eval-config.nix") {
    system = "aarch64-linux";
    modules = [
      ../gravity.nix
      {
        nixpkgs.overlays = [ gravityOverlay ];
        fileSystems."/" = {
          device = "/dev/disk/by-label/gravity-root";
          fsType = "btrfs";
        };
        boot.loader.grub.enable = false;
        boot.loader.systemd-boot.enable = false;
        boot.initrd.systemd.emergencyAccess = false;
        system.stateVersion = "26.05";
      }
    ];
  };
  cfg = eval.config;

  # Force the whole system closure evaluation, the Gravity Mesa overlay
  # included, so a broken composition fails here and not on a real machine.
  toplevelDrvPath = cfg.system.build.toplevel.drvPath;
  mesaDrvPath = (import nixpkgsPath {
    system = "aarch64-linux";
    overlays = [ gravityOverlay ];
  }).mesa.drvPath;

  checks = {
    # Pinned here on purpose: when fetch/fetch-kernel.sh bumps the kernel it
    # rewrites gravity.nix, and this check is what fails until the bump is
    # carried into the test too.
    kernel-release =
      cfg.boot.kernelPackages.kernel.modDirVersion
      == "7.3.0-544.gravity.fc44.aarch64+16k";
    kernel-params =
      lib.lists.sublist 0 3 cfg.boot.kernelParams
      == [ "rootwait" "idle=nop" "arm64.nowfxt" ];
    kernel-16k-pages =
      cfg.boot.kernelPackages.kernel.config.isYes "ARM64_16K_PAGES";
    device-tree-disabled = !cfg.hardware.deviceTree.enable;
    firmware-is-single-derivation = lib.isDerivation cfg.hardware.firmware;
    graphics-enabled = cfg.hardware.graphics.enable;
    toplevel-evaluates = lib.isString toplevelDrvPath && toplevelDrvPath != "";
    gravity-mesa-evaluates = lib.isString mesaDrvPath && mesaDrvPath != "";
  };

  failures = lib.filterAttrs (_: ok: !ok) checks;
in
if failures == { } then
  "module-eval: all ${toString (lib.length (lib.attrNames checks))} checks passed"
else
  throw "module-eval failed: ${lib.concatStringsSep ", " (lib.attrNames failures)}"
