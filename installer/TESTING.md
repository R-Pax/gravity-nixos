# Testing the nixOS entry with the Gravity installer on macOS

The Gravity macOS installer reads an os_list catalog and a package repository
from any https or file:// source, and this repository is laid out to be that
repository directly:

```
gravity-nixos/               <-- --repository <this>
├── installer/os_list-nixos.json   <-- --catalog <this>
├── os/<the package zip>           built or copied in, gitignored
└── boot/m1n1.bin (+ .sha256)      tracked, byte-identical to the CDN's
```

Relative paths in the entry resolve inside the repository root: `package` to
`os/`, `boot_object` and `next_object` to `boot/`.

# Producing the package zip

The image build runs on aarch64-linux only (the root image is populated
inside a qemu VM with 9p shares, which macOS cannot host). On the linux side,
with this repo checked out:

```
./fetch/fetch-kernel.sh      # once, needs the Gravity ESP mounted for the firmware
./image/build-image.sh       # around 25 GiB of free space, unprivileged
```

The build places the zip in `os/` and rewrites `installer/os_list-nixos.json`
to name it, so after every build the repository root is a complete, current
installer repository.

# Running the installer

Clone this repository on the Mac, get the zip from the linux side into `os/`
(scp it over before wiping the linux install, or carry it on a USB stick,
exFAT works), then from macOS with the installer built from the public
installer repo:

```
gravity-installer --tui --catalog installer/os_list-nixos.json --repository .
```

# Expect

1. The picker shows the nixOS entry for board j773g with no developer flags
   (the machine's iBoot firmware must match the entry's supported_fw pin).
2. The installer warns it will remove the existing partitions. This is real:
   everything on the target APFS container goes, back up first.
3. After the flash and the reboot the chain is iBoot, m1n1, u-boot, GRUB,
   then the Gravity kernel and the NixOS stage-1.
4. First login is `user` with an empty password, GNOME Initial Setup runs in
   the session, and the account is expired on that first boot so a real
   password gets set before sudo works.

# Known gaps

- The internal speakers stay silent until the beatdropd safety stack ships
  through the platform module; the kernel holds the speaker lease meanwhile.
- The m1n1/u-boot handoff to GRUB is the one part of the chain qemu cannot
  exercise (the qemu boot test boots the ESP through edk2), so the Mac itself
  is its first real run.
- The empty-password GDM login has only been exercised through the qemu boot
  test, not through a real GDM.
