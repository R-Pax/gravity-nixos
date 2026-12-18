#!/usr/bin/env bash
# Boots the real built image (ESP + boot.img + root.img) in qemu. m1n1/u-boot
# cannot run on the virt machine, so edk2 boots the ESP's shim/grub directly;
# the rest of the chain (GRUB config, Gravity kernel, NixOS stage-1 on btrfs)
# is exactly what the image ships. Works on scratch copies so the build
# artifacts stay untouched.
#
# TCG instead of KVM on purpose: under KVM the 16k guest kernel on a 16k host
# stalls with dead RCU grace periods at any gic-version, while the same image
# boots cleanly under TCG emulation.
#
# Usage: bash test/boot-test.sh
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(dirname -- "$SCRIPT_DIR")"
BUILD="$REPO_DIR/build"
TEST=/tmp/boottest

# qemu and mtools do not have to be installed, nix provides both; the edk2
# firmware this test boots ships inside the qemu package itself.
for out in $(nix --extra-experimental-features 'nix-command flakes' \
    build nixpkgs#qemu nixpkgs#mtools --no-link --print-out-paths); do
    export PATH="$out/bin:$PATH"
done
for tool in qemu-system-aarch64 mkfs.vfat mmd mcopy truncate; do
    command -v "$tool" >/dev/null 2>&1 || { echo "$tool is missing even after the nix build"; exit 1; }
done

QEMU_SHARE="$(dirname -- "$(dirname -- "$(command -v qemu-system-aarch64)")")/share/qemu"
EDK2="$QEMU_SHARE/edk2-aarch64-code.fd"
[[ -f "$EDK2" ]] || { echo "edk2 firmware not found at $EDK2"; exit 1; }

# The ESP volume id comes from the same file the build reads, so this test
# can never drift from what the installer will stamp.
ESP_VOL_ID="$(nix-instantiate --eval --json --strict "$REPO_DIR/image/uuids.nix" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["espVolumeId"].removeprefix("0x"))')"

log() { printf '\033[1;36m==> %s\033[0m\n' "$*"; }

rm -rf "$TEST"
mkdir -p "$TEST"

log "Preparing the scratch disks"
cp --sparse=always "$BUILD/root.img" "$TEST/root.img"
cp "$BUILD/boot.img" "$TEST/boot.img"

log "Building the ESP"
truncate -s 524288000 "$TEST/esp.vfat"
mkfs.vfat -i "$ESP_VOL_ID" "$TEST/esp.vfat"
cd "$BUILD/esp"
find . -mindepth 1 -type d | sort | while read -r dir; do
    mmd -i "$TEST/esp.vfat" "::${dir#./}"
done
find . -type f | sort | while read -r file; do
    mcopy -n -o -i "$TEST/esp.vfat" -- "$file" "::${file#./}"
done
cd - >/dev/null

log "Booting under edk2 (TCG, this takes a few minutes)"
# The console log is the test output. qemu sits at the login prompt forever,
# so the wait loop kills it once the markers show up; the timeout is only the
# upper bound for a boot that never gets there.
timeout 900 qemu-system-aarch64 \
    -M virt,gic-version=max -accel tcg -cpu max -m 3072 -smp 4 \
    -bios "$EDK2" \
    -drive file="$TEST/esp.vfat",format=raw,if=virtio \
    -drive file="$TEST/boot.img",format=raw,if=virtio \
    -drive file="$TEST/root.img",format=raw,if=virtio \
    -no-reboot -nographic < /dev/null > "$TEST/console.log" 2>&1 &
QEMU_PID=$!
for _ in $(seq 1 180); do
    sleep 5
    grep -aq "nixos login:" "$TEST/console.log" 2>/dev/null && break
    kill -0 "$QEMU_PID" 2>/dev/null || break
done
kill "$QEMU_PID" 2>/dev/null
wait "$QEMU_PID" 2>/dev/null || true

for marker in "Booting \`NixOS 26.05 (Gravity kernel)'" "nixos login:"; do
    grep -aq "$marker" "$TEST/console.log" \
        || { echo "the boot never reached: $marker"; exit 1; }
done
echo "boot test passed: GRUB, the Gravity kernel and stage-1 all came up"
