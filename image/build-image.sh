#!/usr/bin/env bash
# Builds the Gravity installer package zip for nixOS: an esp/ directory with
# the m1n1/u-boot/GRUB chain taken from the reference Gravity zip, a Boot
# partition image with the native GRUB menuentry, and a Root partition image
# with the NixOS closure on btrfs subvolumes. The Root image is populated
# inside a throwaway QEMU VM, so the whole build runs as an unprivileged
# user, and the zip layout matches what the installer's os_list entries
# consume.
#
# Usage: bash image/build-image.sh
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(dirname -- "$SCRIPT_DIR")"
BUILD_DIR="$REPO_DIR/build"

log() { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# -------------- constants --------------

# The reference Gravity zip carries the esp/ tree and the icon the installer
# expects. Its members are pulled by byte range and pinned by checksum, so a
# republished upstream zip fails loudly here instead of silently changing the
# boot chain.
GRAVITY_ZIP_URL="https://cdn.gravitylinux.org/os/gravity-44-gnome-20261213T090621Z.zip"

ESP_PART_BYTES=524288000
BOOT_PART_BYTES=1073741824
ROOT_PART_BYTES=13515096064
BOOT_LABEL="BOOT"
ROOT_LABEL="nixos"
ZIP_STAMP="$(date -u +%Y%m%dT%H%M%SZ)"
ZIP_NAME="nixos-26.05-gnome-${ZIP_STAMP}.zip"

# esp members: name|local header offset|compressed|uncompressed|crc32|sha256.
# Offsets and crc32 values come from the zip's central directory; the sha256
# pins are the recorded identity of each binary.
read -r -d '' ESP_MEMBERS <<'PINTABLE' || true
esp/EFI/BOOT/BOOTAA64.EFI|199|434678|1045768|b7034fc0|24320d316702ae9ab3dd025eb39a267d333156da4db9ff573b57f7caade15c19
esp/EFI/BOOT/bootx64.efi|434960|434678|1045768|b7034fc0|24320d316702ae9ab3dd025eb39a267d333156da4db9ff573b57f7caade15c19
esp/EFI/BOOT/fbaa64.efi|869720|45992|120688|a2b2f1c8|357f70ea35cc7b64df940efac46010d0609a54502b43da6901c9aa80a4fe3265
esp/EFI/BOOT/mmaa64.efi|915793|376139|912240|da727ca5|b3e44133a5118546514beab665dd5a2ec2b5548737f8cc08d6860a3c3352df68
esp/EFI/fedora/BOOTAA64.CSV|1292086|78|112|2908a1eb|8c5862d8d0629552f155247f2e0233497136383e3791b7ecde05fb588a781845
esp/EFI/fedora/grub.cfg|1292249|105|124|052bacba|eb812b3997393e90e593ce62af86fa96d1ecf0d420fc81f886d93e0d0b530bec
esp/EFI/fedora/grubaa64.efi|1292435|1998267|4403624|dff47513|c403bc8b58aa6462f13258b5b7229578f9b616045e776d50a77cf06dafeddd7c
esp/EFI/fedora/mmaa64.efi|3290787|376139|912240|da727ca5|b3e44133a5118546514beab665dd5a2ec2b5548737f8cc08d6860a3c3352df68
esp/EFI/fedora/shim.efi|3667009|434678|1045768|b7034fc0|24320d316702ae9ab3dd025eb39a267d333156da4db9ff573b57f7caade15c19
esp/EFI/fedora/shimaa64.efi|4101768|434678|1045768|b7034fc0|24320d316702ae9ab3dd025eb39a267d333156da4db9ff573b57f7caade15c19
esp/m1n1/boot.bin|4536598|1305176|5727227|ae52b9d2|e03f8678355e8fdeb6d4906f526a30d25d9896b1d35ac0c7ce774f82aed20ac6
gravity.icns|4307026253|71531|75399|c5cf71f1|0d2d69f53c8c81e7027ddb7a46b470c69351397f1ec5761e9eec5a3cb58edb16
PINTABLE

# -------------- preflight --------------

for tool in nix python3 curl mkfs.ext4 mkfs.btrfs cpio gzip truncate; do
    command -v "$tool" >/dev/null 2>&1 || die "$tool is required but not in PATH"
done

for asset in assets/vmlinuz assets/kernel.config assets/modules assets/firmware/vendor; do
    [[ -e "$REPO_DIR/$asset" ]] || die "missing $asset; run fetch/fetch-kernel.sh first"
done

# Clear a previous build before measuring free space, so stale artifacts
# from an interrupted run do not trip the gate.
rm -rf "$BUILD_DIR"

AVAILABLE_KIB="$(df -Pk "$REPO_DIR" | awk 'NR == 2 { print $4 }')"
[[ "$AVAILABLE_KIB" =~ ^[0-9]+$ ]] || die "could not determine free space"
# The measured peak is around 15 GiB (the populated root image, the boot
# image, and the finished zip); 25 GiB keeps a safety margin on top.
if (( AVAILABLE_KIB / 1024 / 1024 < 25 )); then
    die "the build needs around 25 GiB of free space (found $(( AVAILABLE_KIB / 1024 / 1024 )) GiB)"
fi

mkdir -p "$BUILD_DIR/gcroots" "$BUILD_DIR/vm"

NIX_FLAGS=(--extra-experimental-features 'nix-command flakes')

# -------------- pinned inputs --------------

read_lock_rev() {
    python3 - "$REPO_DIR/flake.lock" "$1" <<'PYEOF'
import json, sys
lock, input_name = sys.argv[1], sys.argv[2]
root = json.load(open(lock))
node = root["nodes"][root["root"]]["inputs"][input_name]
print(root["nodes"][node]["locked"]["rev"])
PYEOF
}

NIXPKGS_REV="$(read_lock_rev nixpkgs)" || die "could not read nixpkgs from flake.lock"
FIRN_REV="$(read_lock_rev firn)" || die "could not read firn from flake.lock"

log "Resolving the pinned nixpkgs ($NIXPKGS_REV)"
NIXPKGS_PATH="$(nix "${NIX_FLAGS[@]}" flake metadata --json "github:NixOS/nixpkgs/$NIXPKGS_REV" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["path"])')" \
    || die "could not resolve the pinned nixpkgs revision (network?)"

log "Resolving the pinned Firn ($FIRN_REV)"
FIRN_PATH="$(nix "${NIX_FLAGS[@]}" flake metadata --json "github:Youwes09/Firn/$FIRN_REV" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["path"])')" \
    || die "could not resolve the pinned Firn revision (network?)"

# The fixed filesystem identifiers come from the same file the image
# configuration reads, so the installer partitions and the baked GRUB
# menuentry can never disagree.
UUIDS_JSON="$(nix-instantiate --eval --json --strict "$SCRIPT_DIR/uuids.nix")" \
    || die "could not evaluate image/uuids.nix"
ROOT_UUID="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["rootUuid"])' <<<"$UUIDS_JSON")"
BOOT_UUID="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["bootUuid"])' <<<"$UUIDS_JSON")"
ESP_VOLUME_ID="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["espVolumeId"])' <<<"$UUIDS_JSON")"

# Keep the pinned sources alive: the image's /etc/nixos flake points at them.
nix-store --add-root "$BUILD_DIR/gcroots/nixpkgs" --indirect -r "$NIXPKGS_PATH" >/dev/null \
    || warn "could not root the pinned nixpkgs; garbage collection may break /etc/nixos rebuilds"
nix-store --add-root "$BUILD_DIR/gcroots/firn" --indirect -r "$FIRN_PATH" >/dev/null \
    || warn "could not root the pinned Firn; garbage collection may break /etc/nixos rebuilds"

# -------------- nix build --------------

log "Resolving the image system closure"
BUILD_ATTRS=(toplevel bootInstallHook closureInfo vmKernel vmBusybox vmKmod vmQemu vmBtrfsProgs)
mapfile -t BUILD_DRVS < <(nix-instantiate "$SCRIPT_DIR/build-toplevel.nix" \
    $(printf -- '-A %s ' "${BUILD_ATTRS[@]}") \
    --argstr nixpkgsPath "$NIXPKGS_PATH" --argstr firnPath "$FIRN_PATH") \
    || die "could not evaluate image/build-toplevel.nix"
[[ "${#BUILD_DRVS[@]}" -eq "${#BUILD_ATTRS[@]}" ]] || die "unexpected derivation count from the evaluation"

# Each attr realises only its out output; a plain nix-store -r on the drv
# would also pull every other output, qemu alone carries a 1.2 GiB debug one.
declare -A OUT_PATH
for index in "${!BUILD_ATTRS[@]}"; do
    OUT_PATH["${BUILD_ATTRS[$index]}"]="$(nix "${NIX_FLAGS[@]}" build \
        --no-link --print-out-paths "${BUILD_DRVS[$index]}^out" | tail -1)" \
        || die "could not build ${BUILD_ATTRS[$index]}"
done

TOPLEVEL="${OUT_PATH[toplevel]}"
BOOT_HOOK="${OUT_PATH[bootInstallHook]}"
CLOSURE_INFO="${OUT_PATH[closureInfo]}"
VM_KERNEL="${OUT_PATH[vmKernel]}"
VM_BUSYBOX="${OUT_PATH[vmBusybox]}"
VM_KMOD="${OUT_PATH[vmKmod]}"
VM_QEMU="${OUT_PATH[vmQemu]}"
VM_BTRFS_PROGS="${OUT_PATH[vmBtrfsProgs]}"

# The formatter VM loads its modules from the kernel's separate modules
# output; the plain out output only carries the kernel image.
VM_KERNEL_MODULES="$(nix "${NIX_FLAGS[@]}" build --no-link --print-out-paths \
    "${BUILD_DRVS[3]}^out,modules" | grep -- '-modules$')" \
    || die "the VM kernel carries no modules output"

nix-store --add-root "$BUILD_DIR/gcroots/toplevel" --indirect -r "$TOPLEVEL" >/dev/null \
    || warn "could not root the toplevel; garbage collection may remove it between steps"
nix-store --add-root "$BUILD_DIR/gcroots/closure-info" --indirect -r "$CLOSURE_INFO" >/dev/null || true

[[ -x "$TOPLEVEL/init" && -f "$TOPLEVEL/kernel-params" ]] || die "the toplevel does not look like a NixOS system closure"

# -------------- boot partition staging --------------

log "Staging the Boot partition contents"
GRUB_BOOT_DIR="$BUILD_DIR/boot-dir" "$BOOT_HOOK" "$TOPLEVEL" \
    || die "the boot staging hook failed"

for staged in boot-dir/gravity/Image boot-dir/gravity/initrd boot-dir/grub2/grub.cfg; do
    [[ -s "$BUILD_DIR/$staged" ]] || die "the boot staging hook did not produce $staged"
done
grep -q "root=UUID=" "$BUILD_DIR/boot-dir/grub2/grub.cfg" || die "the staged grub.cfg has no root= line"

# -------------- root image VM --------------

log "Assembling the formatter VM initrd"
# The initrd stays minimal: busybox plus the init script. kmod and
# btrfs-progs run off the read-only /nix/store share through PATH, and
# modprobe points at the kernel's full module tree on the same share, so
# nothing from the module tree is copied or depmod'ed here.
INITRD_DIR="$BUILD_DIR/vm/initrd"
rm -rf "$INITRD_DIR"
mkdir -p "$INITRD_DIR/bin" "$INITRD_DIR/tmp" "$INITRD_DIR/proc" "$INITRD_DIR/sys" \
    "$INITRD_DIR/dev" "$INITRD_DIR/mnt" "$INITRD_DIR/root"
install -m 0755 "$VM_BUSYBOX/bin/busybox" "$INITRD_DIR/bin/busybox"

CLOSURE_COUNT="$(wc -l < "$CLOSURE_INFO/store-paths")"
IMAGE_NIX="$(grep -E -- '-nix-[0-9.]+$' "$CLOSURE_INFO/store-paths" | head -1)"
[[ -n "$IMAGE_NIX" ]] || die "could not find nix inside the image closure"

cat > "$BUILD_DIR/vm/init" <<EOF_INIT
#!/bin/busybox sh
/bin/busybox --install -s /bin
export PATH=/bin HOME=/root TMPDIR=/tmp
# nix resolves the invoking user through getpwuid and dies without a passwd
# entry, so the initrd carries a minimal one.
mkdir -p /etc
echo root:x:0:0:root:/root:/bin/sh > /etc/passwd
set -e

mount -t proc proc /proc
mount -t sysfs sysfs /sys
mount -t devtmpfs devtmpfs /dev || true
mkdir -p /mnt/nixstore /mnt/repo /mnt/target /nix

mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000 nixstore /mnt/nixstore
mount -t 9p -o trans=virtio,version=9p2000.L,msize=512000 repo /mnt/repo
echo "VMSTEP: shares mounted"

# Store binaries resolve their dependencies against /nix/store, so the share
# takes that place; kmod and btrfs-progs come off the share as well.
ln -s /mnt/nixstore /nix/store
export PATH="/mnt/nixstore/${VM_KMOD##*/}/bin:/mnt/nixstore/${VM_BTRFS_PROGS##*/}/bin:\$PATH"

# crc32c supplies the btrfs checksum hash; without it open_ctree fails -2,
# which busybox mount surfaces as a misleading "No such file or directory".
for module in crc32c virtio_pci virtio_blk 9p 9pnet 9pnet_virtio btrfs; do
    modprobe -d "/mnt/nixstore/${VM_KERNEL_MODULES##*/}" "\$module" || echo "WARNING: modprobe \$module failed"
done
echo "VMSTEP: modules loaded"

# The filesystem UUID is fixed so it matches the root= line the boot staging
# hook bakes into the menuentry; the installer writes this image verbatim.
mkfs.btrfs -f -L ${ROOT_LABEL} -U ${ROOT_UUID} /dev/vda
mount /dev/vda /mnt/target
btrfs subvolume create /mnt/target/nixos
btrfs subvolume create /mnt/target/home
# Keep the /home mount point in the root subvolume for the separate home
# subvolume that is mounted in the initrd before user activation.
mkdir -p /mnt/target/nixos/nix/store /mnt/target/nixos/nix/var /mnt/target/nixos/etc/nixos /mnt/target/nixos/boot /mnt/target/nixos/root /mnt/target/nixos/var /mnt/target/nixos/home
echo "VMSTEP: subvolumes created"

count=0
while read -r path; do
    cp -a "/mnt/nixstore\${path#/nix/store}" "/mnt/target/nixos/nix/store/"
    count=\$((count + 1))
done < "${CLOSURE_INFO}/store-paths"
echo "VMSTEP: copied \$count store paths"

for item in gravity.nix LICENSE README.md test fetch; do
    cp -a "/mnt/repo/\$item" /mnt/target/nixos/etc/nixos/
done
# The image directory carries the build's own working directory; the guest
# gets the sources, not the artifacts of the build that is still running.
cp -a /mnt/repo/image /mnt/target/nixos/etc/nixos/image
rm -rf /mnt/target/nixos/etc/nixos/image/build
cp -a /mnt/repo/assets /mnt/target/nixos/etc/nixos/assets
chown -R 0:0 /mnt/target/nixos/etc

cat > /mnt/target/nixos/etc/nixos/flake.nix <<'EOF_FLAKE'
{
  description = "nixOS on Gravity hardware, the image's starting configuration";

  inputs = {
    nixpkgs.url = "path:${NIXPKGS_PATH}";

    # Use the Mesa version from Gravity Linux for proper M4 graphics support.
    firn = {
      url = "path:${FIRN_PATH}";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs = inputs@{ self, nixpkgs, firn, ... }: {
    nixosModules.default = { ... }: {
      imports = [ ./gravity.nix ];
      nixpkgs.overlays = [
        (final: prev: {
          mesa = final.callPackage (firn.outPath + "/pkgs/mesa") {
            mesa = prev.mesa;
          };
        })
      ];
    };

    nixosConfigurations.nixos = nixpkgs.lib.nixosSystem {
      system = "aarch64-linux";
      modules = [
        self.nixosModules.default
        ./image/default-config.nix
      ];
    };
  };
}
EOF_FLAKE
echo "VMSTEP: configuration staged"

touch /mnt/target/nixos/etc/NIXOS
# The registration and the query root are read through the share while the
# symlink still points there.
cp "${CLOSURE_INFO}/registration" /tmp/registration
cp "${CLOSURE_INFO}/store-paths" /tmp/store-paths

# Bind the copied store over /nix/store so the registration paths resolve as
# themselves; the database lands in the target's var through the second bind
# and carries /nix/store paths exactly as the booted system reads them.
rm /nix/store
mkdir /nix/store /nix/var
mount --bind /mnt/target/nixos/nix/store /nix/store
mount --bind /mnt/target/nixos/nix/var /nix/var
"${IMAGE_NIX}/bin/nix-store" --load-db < /tmp/registration
echo "VMSTEP: registration ok"

# Query the toplevel through the target database; the closure must come back
# complete, which proves the copy and the registration agree.
"${IMAGE_NIX}/bin/nix-store" -qR "/nix/store/$(basename "${TOPLEVEL}")" > /tmp/query-count.txt
echo "VMSTEP: db closure \$(wc -l < /tmp/query-count.txt) paths"

umount /nix/var /nix/store /mnt/target /mnt/nixstore /mnt/repo
sync
poweroff -f
EOF_INIT

install -m 0755 "$BUILD_DIR/vm/init" "$INITRD_DIR/init"
(cd "$INITRD_DIR" && find . -print0 | cpio --null -o -H newc --quiet) | gzip -1 > "$BUILD_DIR/vm/initrd.cpio.gz"

log "Populating the Root image inside a VM"
if [[ -w /dev/kvm ]]; then
    ACCEL="kvm"; CPU="host"; VM_TIMEOUT=1800
else
    ACCEL="tcg"; CPU="max"; VM_TIMEOUT=7200
    warn "/dev/kvm is not writable, falling back to emulation (this will take a while)"
fi

truncate -s "$ROOT_PART_BYTES" "$BUILD_DIR/root.img"
# stdin is detached because qemu's -nographic serial mux reads it; a
# backgrounded process group would be stopped with SIGTTIN on that read.
timeout "$VM_TIMEOUT" "$VM_QEMU/bin/qemu-system-aarch64" \
    -M virt -accel "$ACCEL" -cpu "$CPU" -m 4096 -smp 4 \
    -kernel "$VM_KERNEL/Image" \
    -initrd "$BUILD_DIR/vm/initrd.cpio.gz" \
    -append "console=ttyAMA0 panic=1" \
    -drive file="$BUILD_DIR/root.img",format=raw,if=virtio \
    -virtfs local,path=/nix/store,mount_tag=nixstore,security_model=none,readonly=on,id=nixshare \
    -virtfs local,path="$REPO_DIR",mount_tag=repo,security_model=none,readonly=on,id=reposhare \
    -no-reboot -nographic < /dev/null 2>&1 | tee "$BUILD_DIR/vm.log"
QEMU_EXIT="${PIPESTATUS[0]}"
[[ "$QEMU_EXIT" == "0" ]] || die "the formatter VM failed (exit $QEMU_EXIT, see build/vm.log)"
for marker in "shares mounted" "modules loaded" "subvolumes created" \
    "copied $CLOSURE_COUNT store paths" "configuration staged" \
    "registration ok" "db closure $CLOSURE_COUNT paths"; do
    grep -q "VMSTEP: $marker" "$BUILD_DIR/vm.log" || die "the VM never reported: $marker"
done

# -------------- boot image --------------

log "Creating the Boot partition image"
truncate -s "$BOOT_PART_BYTES" "$BUILD_DIR/boot.img"
mkfs.ext4 -F -q -L "$BOOT_LABEL" -U "$BOOT_UUID" \
    -d "$BUILD_DIR/boot-dir" "$BUILD_DIR/boot.img" \
    || die "mkfs.ext4 failed for boot.img"

# -------------- esp tree --------------

log "Fetching the esp/ tree from the reference Gravity zip"
python3 - "$GRAVITY_ZIP_URL" "$BUILD_DIR" "$ESP_MEMBERS" <<'PYEOF'
import struct, sys, urllib.request, zlib, hashlib, os

zip_url, build_dir, pin_table = sys.argv[1], sys.argv[2], sys.argv[3]
pins = [line.split("|") for line in pin_table.strip().splitlines()]

def fetch_range(start, end):
    request = urllib.request.Request(zip_url, headers={"Range": f"bytes={start}-{end}"})
    with urllib.request.urlopen(request) as response:
        if response.status != 206:
            raise SystemExit(f"the CDN ignored the byte range request (status {response.status})")
        return response.read()

for name, lfh, csize, usize, crc, sha256 in pins:
    lfh, csize, usize = int(lfh), int(csize), int(usize)
    header = fetch_range(lfh, lfh + 29)
    if header[:4] != b"PK\x03\x04":
        raise SystemExit(f"{name}: the zip layout of the reference package changed")
    nlen, elen = struct.unpack("<HH", header[26:30])
    data_off = lfh + 30 + nlen + elen
    raw = fetch_range(data_off, data_off + csize - 1)
    data = zlib.decompress(raw, -15)
    if len(data) != usize:
        raise SystemExit(f"{name}: decompressed to {len(data)} bytes, expected {usize}")
    if format(zlib.crc32(data) & 0xFFFFFFFF, "08x") != crc:
        raise SystemExit(f"{name}: crc32 mismatch")
    if hashlib.sha256(data).hexdigest() != sha256:
        raise SystemExit(f"{name}: sha256 mismatch; the reference zip changed, update ESP_MEMBERS")
    target = os.path.join(build_dir, name)
    os.makedirs(os.path.dirname(target), exist_ok=True)
    with open(target, "wb") as handle:
        handle.write(data)
    print(f"ok {name}")
PYEOF

log "Writing the image's ESP GRUB redirect"
cat > "$BUILD_DIR/esp/EFI/fedora/grub.cfg" <<EOF_ESPCFG
search --fs-uuid --set=root $BOOT_UUID
set prefix=(\$root)/grub2
configfile (\$root)/grub2/grub.cfg
EOF_ESPCFG

# -------------- os_list + zip --------------

log "Writing the os_list entry and the package zip"
python3 - "$BUILD_DIR" "$ZIP_NAME" "$ESP_PART_BYTES" "$BOOT_PART_BYTES" "$ROOT_PART_BYTES" "$ESP_VOLUME_ID" <<'PYEOF'
import json, sys, zipfile, os

build_dir, zip_name, esp_bytes, boot_bytes, root_bytes, esp_volume_id = sys.argv[1:7]

entry = {
    "name": "NixOS 26.05 GNOME (" + zip_name.split("-gnome-")[1].removesuffix(".zip") + ")",
    "default_os_name": "NixOS",
    "boot_object": "m1n1.bin",
    "next_object": "m1n1/boot.bin",
    "package": zip_name,
    "icon": "gravity.icns",
    "supported_fw": ["26.6.2"],
    "extras": [],
    "partitions": [
        {
            "name": "EFI",
            "type": "EFI",
            "size": f"{esp_bytes}B",
            "format": "fat",
            "volume_id": esp_volume_id,
            "copy_firmware": True,
            "copy_installer_data": True,
            "source": "esp",
        },
        {"name": "Boot", "type": "Linux", "size": f"{boot_bytes}B", "image": "boot.img"},
        {"name": "Root", "type": "Linux", "size": f"{root_bytes}B", "expand": True, "image": "root.img"},
    ],
    "supported_boards": ["j773g"],
}
with open(os.path.join(build_dir, "os_list-nixos.json"), "w") as handle:
    json.dump({"os_list": [entry]}, handle, indent=2)
    handle.write("\n")

members = []
for base, dirs, files in os.walk(os.path.join(build_dir, "esp")):
    dirs.sort()
    rel_base = os.path.relpath(base, build_dir)
    # Every directory gets an entry, including esp/ itself, matching the
    # reference zip's member list.
    members.append(rel_base + "/")
    for name in sorted(files):
        members.append(os.path.join(rel_base, name))
members += ["boot.img", "root.img", "gravity.icns"]

with zipfile.ZipFile(os.path.join(build_dir, zip_name), "w", zipfile.ZIP_DEFLATED, compresslevel=6) as archive:
    for member in members:
        info = zipfile.ZipInfo(member, date_time=(2026, 1, 1, 0, 0, 0))
        info.compress_type = zipfile.ZIP_DEFLATED
        path = os.path.join(build_dir, member)
        if member.endswith("/"):
            info.external_attr = (0o40755 << 16) | 0x10
            archive.writestr(info, b"")
        else:
            info.external_attr = 0o644 << 16
            # Stream in chunks; reading a whole partition image into memory
            # runs the 13.5 GiB root image into the OOM killer. Members above
            # the 4 GiB zip32 limit need zip64, like the reference zip's own
            # root.img member.
            force_zip64 = os.path.getsize(path) >= 0xFFFFFFFF
            with archive.open(info, "w", force_zip64=force_zip64) as member_file:
                with open(path, "rb") as handle:
                    while True:
                        chunk = handle.read(4 * 1024 * 1024)
                        if not chunk:
                            break
                        member_file.write(chunk)
print("zip written:", zip_name)
PYEOF

# The repository root doubles as a working Gravity installer repository: the
# tracked copy of the os_list entry travels to installer/, the zip lands in
# os/ next to the tracked boot object, and --repository <repo root> works
# after every build. A stale tracked entry would describe a zip that no
# longer exists.
if [[ -d "$REPO_DIR/installer" ]]; then
    cp "$BUILD_DIR/os_list-nixos.json" "$REPO_DIR/installer/os_list-nixos.json"
fi
mkdir -p "$REPO_DIR/os"
ln -f "$BUILD_DIR/$ZIP_NAME" "$REPO_DIR/os/$ZIP_NAME"

# -------------- verification --------------

log "Verifying the artifacts"
[[ "$(stat -c%s "$BUILD_DIR/boot.img")" -eq "$BOOT_PART_BYTES" ]] || die "boot.img has the wrong size"
[[ "$(stat -c%s "$BUILD_DIR/root.img")" -eq "$ROOT_PART_BYTES" ]] || die "root.img has the wrong size"

DUMPE2FS="$(dumpe2fs -h "$BUILD_DIR/boot.img" 2>/dev/null)" || die "could not read the boot.img superblock"
grep -q "$BOOT_UUID" <<<"$DUMPE2FS" || die "boot.img does not carry the expected filesystem UUID"
grep -q "Filesystem volume name:.*$BOOT_LABEL" <<<"$DUMPE2FS" || die "boot.img does not carry the expected label"
debugfs -R 'cat /grub2/grub.cfg' "$BUILD_DIR/boot.img" 2>/dev/null | grep -q "init=$TOPLEVEL/init" \
    || die "the boot.img menuentry does not point at the built toplevel"

BTRFS_SUPER="$(btrfs inspect-internal dump-super "$BUILD_DIR/root.img")" || die "could not read the root.img superblock"
grep -q "label.*$ROOT_LABEL" <<<"$BTRFS_SUPER" || die "root.img does not carry the expected label"
grep -q "$ROOT_UUID" <<<"$BTRFS_SUPER" || die "root.img does not carry the expected filesystem UUID"
# The dir items prove the names and the root tree items prove they are
# subvolumes of their own, not plain directories.
for subvol in nixos home; do
    btrfs inspect-internal dump-tree -t 5 "$BUILD_DIR/root.img" 2>/dev/null | grep -q "name: $subvol\b" \
        || die "root.img is missing the $subvol subvolume"
done
[[ "$(btrfs inspect-internal dump-tree -t 1 "$BUILD_DIR/root.img" 2>/dev/null | grep -Ec 'key \((256|257) ROOT_ITEM 0\)' || true)" -eq 2 ]] \
    || die "root.img is missing the subvolume root items"

python3 - "$BUILD_DIR" "$ZIP_NAME" <<'PYEOF'
import json, sys, zipfile, os
build_dir, zip_name = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(os.path.join(build_dir, zip_name)) as archive:
    bad = archive.testzip()
    if bad is not None:
        raise SystemExit(f"corrupt zip member: {bad}")
    names = set(archive.namelist())
    for required in ["boot.img", "root.img", "gravity.icns", "esp/EFI/fedora/grub.cfg", "esp/m1n1/boot.bin"]:
        if required not in names:
            raise SystemExit(f"zip is missing {required}")
    boot_member = archive.getinfo("boot.img")
    root_member = archive.getinfo("root.img")
    if boot_member.file_size != 1073741824 or root_member.file_size != 13515096064:
        raise SystemExit("the partition images inside the zip have the wrong size")
print("zip members verified")
PYEOF

python3 - "$BUILD_DIR/os_list-nixos.json" <<'PYEOF'
import json, sys
document = json.load(open(sys.argv[1]))
assert set(document) == {"os_list"}
assert len(document["os_list"]) == 1
entry = document["os_list"][0]
assert entry["supported_boards"] == ["j773g"]
assert entry["supported_fw"] == ["26.6.2"]
sizes = {p["name"]: p["size"] for p in entry["partitions"]}
assert sizes["Boot"] == "1073741824B"
assert sizes["Root"] == "13515096064B"
assert "expand" in [k for p in entry["partitions"] if p["name"] == "Root" for k in p]
print("os_list verified")
PYEOF

# -------------- summary --------------

log "Build complete"
printf 'zip:      %s\n' "$BUILD_DIR/$ZIP_NAME"
printf 'os_list:  %s\n' "$BUILD_DIR/os_list-nixos.json"
printf 'boot.img: %s\n' "$BUILD_DIR/boot.img"
printf 'root.img: %s\n' "$BUILD_DIR/root.img"
printf '\nsha256:\n'
(cd "$BUILD_DIR" && sha256sum "$ZIP_NAME" boot.img root.img os_list-nixos.json)
