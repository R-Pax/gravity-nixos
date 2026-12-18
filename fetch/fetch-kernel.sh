#!/usr/bin/env bash
# fetch-kernel.sh
#
# Downloads the newest Gravity 16k kernel RPMs from the project's Fedora COPR
# repo, re-wraps them into the nixOS prebuilt-kernel assets (vmlinuz,
# kernel.config, modules and the board DTB) and patches the kernel release in
# gravity.nix to match.
#
# The vendor firmware is not in COPR, on the first run it is extracted from
# the mounted Gravity ESP (/boot/efi/vendorfw/firmware.cpio) and kept
# as-is afterwards.
#
# Usage: bash fetch/fetch-kernel.sh
set -Eeuo pipefail

# -------------- constants --------------
COPR_BASE="https://download.copr.fedorainfracloud.org/results/adevwithanidea/gravity/fedora-44-aarch64"
SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(dirname -- "$SCRIPT_DIR")"
ASSETS_DIR="$REPO_DIR/assets"
MODULE_FILE="$REPO_DIR/gravity.nix"
BOARD_DTB="apple/t8132-j773g.dtb"
FIRMWARE_CPIO="/boot/efi/vendorfw/firmware.cpio"
WORK_DIR="$(mktemp -d /tmp/gravity-nixos-kernel.XXXXXX)"

log()  { printf '\n\033[1;36m==> %s\033[0m\n' "$*"; }
warn() { printf '\033[1;33mWARNING: %s\033[0m\n' "$*" >&2; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

cleanup() { rm -rf "$WORK_DIR"; }
trap cleanup EXIT

command -v curl >/dev/null 2>&1 || die "curl is required."
command -v python3 >/dev/null 2>&1 || die "python3 is required."
[[ -f "$MODULE_FILE" ]] || die "gravity.nix not found at $MODULE_FILE"

# Provision extraction tools from nixpkgs (cached after first use).
# rpm and kmod have extra outputs (man), so the tool is located by scanning
# every printed output for its bin directory.
get_tools() {
    log "Fetching tool store paths (rpm, cpio, kmod) from nixpkgs"
    local nix paths b p found
    nix="$(command -v nix || true)"
    [[ -n "$nix" ]] || die "nix is required to provision rpm2cpio, cpio and depmod."
    paths="$($nix --extra-experimental-features 'nix-command flakes' build nixpkgs#rpm nixpkgs#cpio nixpkgs#kmod --no-link --print-out-paths)" \
        || die "nix build of the extraction tools failed (network?)"
    RPM2CPIO=""; CPIO=""; DEPMOD=""
    for b in rpm2cpio cpio depmod; do
        found=""
        for p in $paths; do
            if [[ -x "$p/bin/$b" ]]; then found="$p/bin/$b"; break; fi
        done
        [[ -n "$found" ]] || die "$b not found in the nixpkgs tool outputs"
        case "$b" in
            rpm2cpio) RPM2CPIO="$found" ;;
            cpio)     CPIO="$found" ;;
            depmod)   DEPMOD="$found" ;;
        esac
    done
}

# Query the COPR repo metadata, find the newest kernel NVR and the payload RPM URLs.
# Sets: LATEST_NVR, LATEST_VER, RPM_URLS (array: core + every modules subpackage).
query_copr() {
    log "Querying COPR repo metadata: $COPR_BASE"
    curl -fsSL --retry 3 --connect-timeout 30 "$COPR_BASE/repodata/repomd.xml" -o "$WORK_DIR/repomd.xml" \
        || die "Cannot reach COPR. Check the network."
    local out
    out="$(python3 - "$WORK_DIR/repomd.xml" "$COPR_BASE" <<'PYEOF'
import gzip
import re
import sys
import urllib.request
import xml.etree.ElementTree as ET

repomd_path, base = sys.argv[1], sys.argv[2]
NSR = {"r": "http://linux.duke.edu/metadata/repo"}
root = ET.parse(repomd_path).getroot()
primary = None
for d in root.findall("r:data", NSR):
    if d.get("type") == "primary":
        primary = d.find("r:location", NSR).get("href")
if not primary:
    sys.exit("primary metadata not found in repomd.xml")

req = urllib.request.Request(f"{base}/{primary}", headers={"User-Agent": "curl/8.0"})
blob = urllib.request.urlopen(req, timeout=180).read()
if primary.endswith(".gz") or blob[:2] == b"\x1f\x8b":
    blob = gzip.decompress(blob)

NSC = {"c": "http://linux.duke.edu/metadata/common"}
proot = ET.fromstring(blob)
pkgs = []
for pkg in proot.findall("c:package", NSC):
    name = pkg.find("c:name", NSC).text
    v = pkg.find("c:version", NSC)
    href = pkg.find("c:location", NSC).get("href")
    pkgs.append((name, v.get("rel"), href))

def relnum(rel):
    m = re.match(r"(\d+)\.", rel or "")
    return int(m.group(1)) if m else -1

core = [p for p in pkgs if p[0] == "kernel-16k-core"]
if not core:
    sys.exit("no kernel-16k-core in repo metadata")
core.sort(key=lambda p: (relnum(p[1]), p[1]))
_, rel, href_core = core[-1]

fname = href_core.rsplit("/", 1)[-1]                       # kernel-16k-core-7.3.0-544.gravity.fc44.aarch64.rpm
nvr = fname[:-len(".aarch64.rpm")][len("kernel-16k-core-"):]  # 7.3.0-544.gravity.fc44

urls = [href_core]
# Fedora >= 43 splits the module tree: modules-core (essential) + modules + extra (+ internal).
# The module index in the RPM payload is absent either way; all of them must be extracted.
mod_pkgs = sorted((p for p in pkgs if p[0].startswith("kernel-16k-modules") and p[1] == rel),
                  key=lambda p: p[0])
if not mod_pkgs:
    sys.exit(f"no kernel-16k-modules* packages for {rel} in repo metadata")
names = {p[0] for p in mod_pkgs}
if "kernel-16k-modules-core" not in names and "kernel-16k-modules" not in names:
    sys.exit(f"repo has neither modules nor modules-core for {rel}; the module set would be incomplete")
for _, _, href in mod_pkgs:
    urls.append(href)
print(nvr)
print("\n".join(urls))
PYEOF
)" || die "COPR metadata parse failed."
    LATEST_NVR="$(sed -n 1p <<< "$out")"
    mapfile -t RPM_URLS <<< "$(sed -n '2,$p' <<< "$out" | sed "s|^|$COPR_BASE/|")"
    LATEST_VER="${LATEST_NVR%%-*}"
    log "Newest kernel in COPR: $LATEST_NVR"
    log "Payload RPMs: ${#RPM_URLS[@]}"
}

# Unpacked kernel release string, e.g. 7.3.0-544.gravity.fc44.aarch64+16k
nvr_to_kver() { printf '%s.aarch64+16k\n' "$1"; }

# Download an RPM, resuming partial files and reusing complete ones.
fetch_rpm() {
    local url="$1" out="$2"
    if [[ -s "$out" ]] && [[ "$(head -c 4 "$out" | od -An -tx1 | tr -d ' \n')" == "edabeedb" ]]; then
        log "Reusing existing download: $out"
        return 0
    fi
    curl -fsSL --retry 3 -C - "$url" -o "$out" || die "download failed: $out"
}

# The vendor firmware is not in COPR, on the first run it is extracted from
# the mounted Gravity ESP and afterwards kept as-is.
ensure_firmware() {
    [[ -s "$ASSETS_DIR/firmware/vendor/.vendorfw.manifest" ]] && return 0
    log "Extracting the vendor firmware from $FIRMWARE_CPIO"
    [[ -s "$FIRMWARE_CPIO" ]] || die "No vendor firmware in assets and $FIRMWARE_CPIO is missing. Mount the Gravity ESP or copy assets/firmware from an existing install."
    local fwtmp="$WORK_DIR/firmware"
    mkdir -p "$fwtmp"
    ( cd "$fwtmp" && "$CPIO" --extract --make-directories --no-absolute-filenames --quiet < "$FIRMWARE_CPIO" ) \
        || die "Could not unpack Gravity's vendor firmware CPIO."
    if [[ -d "$fwtmp/vendorfw" ]]; then
        mkdir -p "$ASSETS_DIR/firmware/vendor"
        cp -a "$fwtmp/vendorfw/." "$ASSETS_DIR/firmware/vendor/"
    else
        die "The firmware CPIO did not contain the expected vendorfw/ tree. No firmware will be guessed."
    fi
    [[ -s "$ASSETS_DIR/firmware/vendor/.vendorfw.manifest" ]] || die "The extracted vendor firmware manifest is missing."
}

# -------------- main --------------
mkdir -p "$WORK_DIR"
get_tools
ensure_firmware
query_copr

log "Downloading kernel RPMs"
i=0
for url in "${RPM_URLS[@]}"; do
    i=$((i+1))
    fetch_rpm "$url" "$WORK_DIR/rpm-$i.rpm"
done
for f in "$WORK_DIR"/rpm-*.rpm; do
    # RPM payload magic: 0xED 0xAB 0xEE 0xDB
    [[ "$(head -c 4 "$f" | od -An -tx1 | tr -d ' \n')" == "edabeedb" ]] || die "Not a valid RPM: $f"
done

# Extract (cpio payload, paths are relative: ./lib/modules/<kver>/...)
EXTRACT_ROOT="$WORK_DIR/root"
rm -rf "$EXTRACT_ROOT"; mkdir -p "$EXTRACT_ROOT"
( cd "$EXTRACT_ROOT"
  for r in "$WORK_DIR"/rpm-*.rpm; do
      "$RPM2CPIO" "$r" | "$CPIO" -idm --quiet || die "extraction failed for $r"
  done ) || die "RPM extraction failed"
KVER="$(nvr_to_kver "$LATEST_NVR")"
KERNEL_DIR="$EXTRACT_ROOT/lib/modules/$KVER"
[[ -d "$KERNEL_DIR" ]] || die "Extracted tree has no lib/modules/$KVER"
[[ -s "$KERNEL_DIR/vmlinuz" ]] || die "vmlinuz missing in extracted tree"
[[ "$(od -An -N2 -t x1 "$KERNEL_DIR/vmlinuz" | tr -d ' \n')" == "4d5a" ]] \
    || die "Extracted vmlinuz lacks the EFI PE (MZ) header of a zboot kernel"
[[ -s "$KERNEL_DIR/config" ]] || die "kernel config missing in extracted tree"
[[ -s "$KERNEL_DIR/dtb/$BOARD_DTB" ]] || die "Board device tree missing in extracted tree"

# Needed to mount root before any module can load: must be built in.
for opt in ARM64_16K_PAGES BLK_DEV_INITRD DEVTMPFS DEVTMPFS_MOUNT EFI EFI_STUB EFI_ZBOOT OF KERNEL_ZSTD NVME_CORE BLK_DEV_NVME NVME_APPLE APPLE_MAILBOX APPLE_SART BTRFS_FS EXT4_FS RD_ZSTD; do
    grep -qx "CONFIG_${opt}=y" "$KERNEL_DIR/config" \
        || die "New kernel lacks built-in CONFIG_${opt}, the machine could not boot this kernel. Aborting (nothing was changed)."
done

log "Generating module dependency index (depmod)"
"$DEPMOD" -b "$EXTRACT_ROOT" "$KVER" || die "depmod failed"
[[ -s "$KERNEL_DIR/modules.dep" ]] || die "depmod produced no modules.dep"
# The initrd module closure copies modules.order as a depmod ordering hint,
# this COPR payload does not ship it, so generate it from the module tree.
if [[ ! -s "$KERNEL_DIR/modules.order" ]]; then
    ( cd "$KERNEL_DIR" && find kernel -type f -name '*.ko*' | sort > modules.order )
fi
[[ -s "$KERNEL_DIR/modules.order" ]] || die "modules.order generation failed"

log "Replacing the kernel assets in $ASSETS_DIR (firmware kept as-is)"
# Surface silent module-set changes before discarding the previous tree: an
# upstream rebuild that loses modules (the 544 build stopped shipping
# centauri.ko.xz) must not pass quietly.
find "$ASSETS_DIR/modules" -name '*.ko*' 2>/dev/null | sort > "$WORK_DIR/modules-before.txt" || true
# Discard only the generated kernel assets from earlier runs, the vendor
# firmware is kept.
rm -rf "$ASSETS_DIR/modules" "$ASSETS_DIR/dtb"
rm -f "$ASSETS_DIR/vmlinuz" "$ASSETS_DIR/kernel.config"
mkdir -p "$ASSETS_DIR/modules" "$ASSETS_DIR/dtb/apple"
install -m 0644 "$KERNEL_DIR/vmlinuz" "$ASSETS_DIR/vmlinuz"
install -m 0644 "$KERNEL_DIR/config" "$ASSETS_DIR/kernel.config"
install -m 0644 "$KERNEL_DIR/dtb/$BOARD_DTB" "$ASSETS_DIR/dtb/$BOARD_DTB"
cp -a "$KERNEL_DIR/." "$ASSETS_DIR/modules/"
# Source/build are host-side symlinks, not runtime kernel modules.
rm -rf "$ASSETS_DIR/modules/build" "$ASSETS_DIR/modules/source"
[[ -s "$ASSETS_DIR/modules/modules.dep" ]] || die "module index missing in assets"

# Warn when the fresh module set lost modules the previous assets carried.
# A config change legitimately drops modules, but silence would hide an
# upstream regression until a driver fails to load on the rebuilt system.
find "$ASSETS_DIR/modules" -name '*.ko*' 2>/dev/null | sort > "$WORK_DIR/modules-after.txt"
if [[ -s "$WORK_DIR/modules-before.txt" ]]; then
    LOST_MODULES="$(comm -23 "$WORK_DIR/modules-before.txt" "$WORK_DIR/modules-after.txt")"
    if [[ -n "$LOST_MODULES" ]]; then
        warn "The fresh module set no longer ships modules present in the previous assets:"
        printf '%s\n' "$LOST_MODULES" | sed 's/^/  /' >&2
    fi
fi

# Patch the kernel release in gravity.nix so the module matches the assets.
log "Patching gravity.nix to kernel $LATEST_NVR"
esc() { printf '%s' "$1" | sed 's/[.[\*^$/]/\\&/g'; }
CONFIGURED_KVER="$(grep -oP 'kernelRelease = "\K[^"]+' "$MODULE_FILE" || true)"
if [[ "$CONFIGURED_KVER" != "$KVER" ]]; then
    [[ -n "$CONFIGURED_KVER" ]] || die "gravity.nix has no kernelRelease line, manual review needed."
    sed -i "s/kernelRelease = \"$(esc "$CONFIGURED_KVER")\";/kernelRelease = \"$(esc "$KVER")\";/" "$MODULE_FILE"
fi
grep -qF "kernelRelease = \"$KVER\";" "$MODULE_FILE" || die "kernelRelease patch did not apply"
# The kernelBase version only changes when the upstream Linux version bumps,
# derive the currently configured one from the release string.
CONFIGURED_VER="${CONFIGURED_KVER%%-*}"
if [[ "$CONFIGURED_VER" != "$LATEST_VER" ]]; then
    sed -i "s/version = \"$(esc "$CONFIGURED_VER")\";/version = \"$(esc "$LATEST_VER")\";/" "$MODULE_FILE"
fi

log "Done: kernel assets are at $LATEST_NVR"
if [[ "$CONFIGURED_KVER" != "$KVER" ]]; then
    printf 'gravity.nix: kernelRelease %s -> %s\n' "$CONFIGURED_KVER" "$KVER"
fi
