# Evaluates the image configuration outside the flake: the flake only sees
# git-tracked files and the kernel assets are deliberately gitignored, so the
# evaluation runs against the nixpkgs and Firn revisions pinned in flake.lock.
{
  nixpkgsPath,
  firnPath,
}:

let
  pkgs = import nixpkgsPath { system = "aarch64-linux"; };

  eval = import (nixpkgsPath + "/nixos/lib/eval-config.nix") {
    system = "aarch64-linux";
    modules = [
      ../gravity.nix
      {
        nixpkgs.overlays = [
          (final: prev: {
            mesa = final.callPackage (firnPath + "/pkgs/mesa") {
              mesa = prev.mesa;
            };
          })
        ];
      }
      ./default-config.nix
    ];
  };
  cfg = eval.config;
in
{
  toplevel = cfg.system.build.toplevel;
  bootInstallHook = cfg.boot.loader.external.installHook;
  closureInfo = pkgs.closureInfo { rootPaths = [ cfg.system.build.toplevel ]; };

  # Tools for the root image formatter VM. They run on the build host only
  # and are never shipped inside the image; the VM runs the nix from the
  # image closure itself.
  vmKernel = pkgs.linuxPackages.kernel;
  vmBusybox = pkgs.pkgsStatic.busybox;
  vmBtrfsProgs = pkgs.btrfs-progs;
  vmKmod = pkgs.kmod;
  vmQemu = pkgs.qemu;
}
