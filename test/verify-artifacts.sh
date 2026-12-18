#!/usr/bin/env bash
# Independent checks on the built image, written against the artifacts
# themselves instead of against build-image.sh's own claims:
#   - the zip's member list and the esp member hashes match the pins in
#     image/build-image.sh,
#   - the boot partition's GRUB config points at the real kernel with the
#     right cmdline and no devicetree override,
#   - the root filesystem carries the /etc/nixos flake with the platform
#     module import and the first-boot user story.
#
# Usage: bash test/verify-artifacts.sh [build-dir]
set -Eeuo pipefail

REPO_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.." && pwd -P)"
BUILD="${1:-$REPO_DIR/build}"

ZIP=$(ls "$BUILD"/nixos-26.05-gnome-*.zip 2>/dev/null | head -n1)
[[ -n "$ZIP" ]] || { echo "no zip in $BUILD, run image/build-image.sh first"; exit 1; }

log() { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
fail() { printf '\033[1;31mFAIL: %s\033[0m\n' "$*"; exit 1; }

TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT

# -------------- zip members and esp pins --------------

log "Zip member list and the esp pins"
# The pins live in build-image.sh as name|offset|csize|usize|crc32|sha256
# lines. Deriving both the expected member list and the hashes from there
# keeps this check from drifting from the build, and no reference download
# is needed.
awk '/PINTABLE/{flag=!flag; next} flag' "$REPO_DIR/image/build-image.sh" > "$TMP/pins.txt"
[[ -s "$TMP/pins.txt" ]] || fail "could not read the pin table out of image/build-image.sh"
python3 - "$ZIP" "$TMP/pins.txt" <<'PYEOF'
import hashlib, sys, zipfile

zip_path, pins_path = sys.argv[1], sys.argv[2]
pins = {}
for line in open(pins_path):
    fields = line.strip().split("|")
    pins[fields[0]] = fields[-1]

# esp/EFI/fedora/grub.cfg is pinned as fetched, then build-image.sh rewrites
# it into the redirect towards the image's own Boot partition; the build
# checks the pin before the rewrite, so only the untouched members are
# compared here.
rewritten = {"esp/EFI/fedora/grub.cfg"}

with zipfile.ZipFile(zip_path) as archive:
    members = sorted(i.filename for i in archive.infolist() if not i.is_dir())
    expected = sorted(set(pins) | {"boot.img", "root.img"})
    if members != expected:
        missing = set(expected) - set(members)
        extra = set(members) - set(expected)
        raise SystemExit(f"member mismatch, missing: {sorted(missing)}, extra: {sorted(extra)}")
    for name, sha256 in sorted(pins.items()):
        if name in rewritten:
            continue
        digest = hashlib.sha256(archive.read(name)).hexdigest()
        if digest != sha256:
            raise SystemExit(f"{name}: sha256 mismatch against the pin in build-image.sh")
print(f"{len(pins) - len(rewritten)} pinned members match, {sorted(rewritten)[0]} checked separately")
PYEOF

# The ESP redirect must point at the image's own Boot partition.
ESP_UUIDS_JSON="$(nix-instantiate --eval --json --strict "$REPO_DIR/image/uuids.nix")" \
    || fail "could not evaluate image/uuids.nix"
BOOT_UUID="$(python3 -c 'import json, sys; print(json.load(sys.stdin)["bootUuid"])' <<<"$ESP_UUIDS_JSON")"
python3 - "$ZIP" "esp/EFI/fedora/grub.cfg" > "$TMP/esp-grub.cfg" <<'PYEOF'
import sys, zipfile
with zipfile.ZipFile(sys.argv[1]) as archive:
    sys.stdout.buffer.write(archive.read(sys.argv[2]))
PYEOF
grep -q "$BOOT_UUID" "$TMP/esp-grub.cfg" || fail "the ESP grub.cfg redirect does not point at the image Boot partition"

# -------------- boot partition --------------

log "Boot partition: native menuentry and the kernel"
debugfs -R "cat /grub2/grub.cfg" "$BUILD/boot.img" > "$TMP/grub.cfg" 2>/dev/null
grep -q "menuentry 'NixOS 26.05 (Gravity kernel)'" "$TMP/grub.cfg" || fail "menuentry missing"
grep -q 'linux /gravity/Image ' "$TMP/grub.cfg" || fail "kernel path wrong"
grep -q 'root=UUID=' "$TMP/grub.cfg" || fail "no root= line"
grep -q 'rootflags=subvol=nixos,compress=zstd:1' "$TMP/grub.cfg" || fail "rootflags wrong"
grep -q 'rootwait idle=nop arm64.nowfxt' "$TMP/grub.cfg" || fail "the gravity kernel args are missing"
grep -q 'initrd /gravity/initrd' "$TMP/grub.cfg" || fail "initrd path wrong"
# The device tree is deliberately not loaded from here; u-boot passes its own
# j773g control tree, so a devicetree line would override the proven chain.
if grep -q 'devicetree' "$TMP/grub.cfg"; then fail "unexpected devicetree line"; fi
debugfs -R "stat /gravity/Image" "$BUILD/boot.img" >/dev/null 2>&1 || fail "kernel image missing"
debugfs -R "stat /gravity/initrd" "$BUILD/boot.img" >/dev/null 2>&1 || fail "initrd missing"

# -------------- root filesystem --------------

log "Root filesystem: /etc/nixos flake and the first-boot user"
# btrfs restore works on the raw image, no root needed; -i skips broken dir
# entries. The path regex keeps the restore to the config sources instead of
# the whole store, and it needs the trailing $ and a pre-created destination.
mkdir -p "$TMP/root"
btrfs restore -i -r 256 "$BUILD/root.img" "$TMP/root" \
    --path-regex '^/(|etc(|/NIXOS|/nixos(|/.*)))$' > /dev/null 2>&1 \
    || fail "btrfs restore could not read root.img"
[[ -f "$TMP/root/etc/NIXOS" ]] || fail "the /etc/NIXOS marker is missing"
[[ -f "$TMP/root/etc/nixos/flake.nix" ]] || fail "the /etc/nixos flake is missing"
grep -q 'nixosConfigurations.nixos' "$TMP/root/etc/nixos/flake.nix" \
    || fail "the flake has no nixosConfigurations.nixos"
grep -q './image/default-config.nix' "$TMP/root/etc/nixos/flake.nix" \
    || fail "the flake does not build the image default config"
grep -q './gravity.nix' "$TMP/root/etc/nixos/flake.nix" \
    || fail "the flake does not import the platform module"
[[ -f "$TMP/root/etc/nixos/gravity.nix" ]] || fail "gravity.nix missing"
[[ -f "$TMP/root/etc/nixos/image/default-config.nix" ]] || fail "default-config.nix missing"
grep -q 'initialHashedPassword = "";' "$TMP/root/etc/nixos/image/default-config.nix" \
    || fail "the first user is not passwordless"
grep -q 'gravity-first-boot' "$TMP/root/etc/nixos/image/default-config.nix" \
    || fail "the first-boot password expiry is missing"
[[ -f "$TMP/root/etc/nixos/assets/vmlinuz" ]] || fail "the kernel assets for in-place rebuilds are missing"

echo "all artifact checks passed"
