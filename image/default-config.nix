# The generic desktop configuration shipped inside the installer image: a
# stock GNOME session on top of the platform module, with the boot staging
# and the first-boot login story handled here. It is deliberately boring so
# that users can copy their own configuration over and keep importing the
# platform module.
{
  config,
  lib,
  pkgs,
  ...
}:

let
  uuids = import ./uuids.nix;

  # Refresh the files the ESP's GRUB redirect points at: the kernel, the
  # initrd and the native menuentry on the Boot partition. The entry is
  # written natively instead of as a BLS file because Fedora GRUB 2.12's BLS
  # parser ignores the devicetree key, so a BLS entry could never carry one.
  # The device tree is not staged here at all: the m1n1/u-boot chain passes
  # its own j773g control tree to the kernel, same as the reference Gravity
  # install. GRUB_BOOT_DIR lets the image build run this same script against
  # a staging tree instead of the mounted Boot partition.
  bootInstallHook = pkgs.writeShellScript "gravity-boot-install" ''
    set -euo pipefail
    toplevel="''${1:?expected the system toplevel as the first argument}"
    boot_dir="''${GRUB_BOOT_DIR:-/boot}"
    entry_dir="$boot_dir/gravity"

    mkdir -p "$entry_dir" "$boot_dir/grub2"
    install -m 0644 "$(readlink -f "$toplevel/kernel")" "$entry_dir/Image"
    install -m 0644 "$(readlink -f "$toplevel/initrd")" "$entry_dir/initrd"

    kernel_params="$(tr '\n' ' ' < "$toplevel/kernel-params")"

    cat > "$boot_dir/grub2/grub.cfg" <<EOF_GRUB
    set default=0
    set timeout=5
    menuentry 'NixOS 26.05 (Gravity kernel)' --id 'nixos' {
        search --no-floppy --fs-uuid --set=boot ${uuids.bootUuid}
        set root=\$boot
        linux /gravity/Image root=UUID=${uuids.rootUuid} rootfstype=btrfs rootflags=subvol=nixos,compress=zstd:1 rw init=$toplevel/init $kernel_params
        initrd /gravity/initrd
    }
    EOF_GRUB
  '';

  # One generic account so GNOME Initial Setup has somewhere to land: NixOS
  # suppresses the GDM-side wizard, so the setup runs inside the user's first
  # session instead. The empty password only works until the first login,
  # where the account is expired below, and sudo sits behind that change.
  firstBootUser = "user";
in
{
  imports = [ ../gravity.nix ];

  # The boot staging hook is the only bootloader integration NixOS needs;
  # the ESP-side chain is static and ships inside the installer zip.
  boot.loader.external.enable = true;
  boot.loader.external.installHook = bootInstallHook;

  # Inherited from Gravity's own kernel command line; without it HDMI audio
  # stays silent on Apple Silicon hardware.
  boot.kernelParams = [ "appledrm.hdmi_audio=1" ];

  fileSystems."/" = {
    device = "/dev/disk/by-uuid/${uuids.rootUuid}";
    fsType = "btrfs";
    options = [
      "compress=zstd:1"
      "subvol=nixos"
      "x-systemd.growfs"
    ];
  };

  # Mount /home in the initrd so user activation cannot create the home in
  # the root subvolume and then hide it under a later mount.
  fileSystems."/home" = {
    neededForBoot = true;
    device = "/dev/disk/by-uuid/${uuids.rootUuid}";
    fsType = "btrfs";
    options = [
      "compress=zstd:1"
      "subvol=home"
    ];
  };

  fileSystems."/boot" = {
    device = "/dev/disk/by-uuid/${uuids.bootUuid}";
    fsType = "ext4";
  };

  services.displayManager.gdm = {
    enable = true;
    # A desktop that suspends on its own while a user is setting it up is
    # more confusing than helpful, same as the NixOS installer media.
    autoSuspend = false;
  };
  services.desktopManager.gnome.enable = true;

  # PipeWire with the ALSA and PulseAudio shims. The kernel gates the
  # internal speakers behind the beatdropd speaker lease, so until the safety
  # stack ships through the platform module they stay silent by design.
  services.pulseaudio.enable = false;
  services.pipewire = {
    enable = true;
    alsa.enable = true;
    pulse.enable = true;
  };

  # The forced password change must be armed before GDM offers the login.
  security.pam.services.gdm.allowNullPassword = true;
  security.pam.services.login.allowNullPassword = true;

  users.mutableUsers = true;
  users.users.${firstBootUser} = {
    isNormalUser = true;
    home = "/home/${firstBootUser}";
    createHome = true;
    description = "User";
    extraGroups = [
      "wheel"
      "networkmanager"
      "video"
      "audio"
      "input"
    ];
    initialHashedPassword = "";
  };

  # The separate home subvolume starts empty. Create the generic account's
  # home through tmpfiles so it does not depend on the user activation backend.
  systemd.tmpfiles.rules = [
    "d /home/${firstBootUser} 0700 ${firstBootUser} users - -"
  ];

  # Expire the default account exactly once, on the first boot.
  systemd.services.gravity-first-boot = {
    description = "Force a password change for the image's default user";
    wantedBy = [ "graphical.target" ];
    before = [ "display-manager.service" ];
    unitConfig.ConditionPathExists = "!/var/lib/gravity-first-boot";
    serviceConfig = {
      Type = "oneshot";
      StateDirectory = "gravity-first-boot";
      ExecStart = "${pkgs.shadow}/bin/chage -d 0 ${firstBootUser}";
    };
  };

  # Users copying their own configuration over expect a working flake CLI.
  nix.settings.experimental-features = [
    "nix-command"
    "flakes"
  ];

  i18n.defaultLocale = "en_US.UTF-8";

  system.stateVersion = "26.05";
}
