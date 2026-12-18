# gravity-nixos

nixOS support for Gravity Linux on Apple Silicon Macs, currently the M4 Mac mini (j773g).
The kernel itself is not built here, it comes prebuilt from Gravity's Fedora COPR repo
and gets re-wrapped into nixOS assets.

# Structure

## gravity.nix

The platform module: the prebuilt Gravity kernel, its vendor firmware, the initrd
and the boot settings the hardware needs. Import it into any nixOS configuration,
the desktop and the personal config stay in the importing repo.

## fetch

fetch-kernel.sh downloads the newest kernel RPMs from the COPR repo, extracts
vmlinuz/modules/config/DTB into assets/ and patches the kernel release in
gravity.nix. The vendor firmware is not in COPR, it is extracted from Gravity's
ESP on the first run and kept as-is afterwards.

## image

build-image.sh produces the package zip the Gravity macOS installer consumes:
an esp/ directory pulled byte-identically from the reference Gravity zip, a
Boot partition image with the GRUB menuentry and a Root partition image with
a complete nixOS closure on btrfs subvolumes, carrying a generic GNOME
configuration that imports the platform module. The root image is populated
inside a throwaway qemu VM, so the whole build runs as an unprivileged user.

## installer

os_list-nixos.json is the installer catalog entry that points at the package
zip, same shape as the official GNOME entry but for j773g. Together with the
tracked boot object in boot/ and a built zip in os/ the repository root is a
working Gravity installer repository; TESTING.md has the recipe.

# Usage

1. Fetch the kernel assets (needs network for COPR):

```
./fetch/fetch-kernel.sh
```

2. Import the module from your flake:

```nix
inputs.gravity-nixos.url = "github:R-Pax/gravity-nixos";

# in your nixosConfigurations modules:
gravity-nixos.nixosModules.default
```

3. Build.

assets/ is gitignored, it is reproducible from the COPR repo plus the ESP firmware.
The installer package zip is built on demand:

```
./image/build-image.sh
```

