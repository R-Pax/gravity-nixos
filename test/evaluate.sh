#!/usr/bin/env bash
# Evaluates the platform module outside the flake: the flake only sees
# git-tracked files and the kernel assets are deliberately gitignored, so the
# evaluation runs against the nixpkgs and Firn revisions pinned in flake.lock.
#
# Usage: bash test/evaluate.sh
set -Eeuo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)"
REPO_DIR="$(dirname -- "$SCRIPT_DIR")"

log() { printf '\033[1;36m==> %s\033[0m\n' "$*"; }
die() { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# Read a flake input's locked revision out of flake.lock.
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
NIXPKGS_PATH="$(nix --extra-experimental-features 'nix-command flakes' flake metadata --json "github:NixOS/nixpkgs/$NIXPKGS_REV" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["path"])')" \
    || die "could not resolve the pinned nixpkgs revision (network?)"

log "Resolving the pinned Firn ($FIRN_REV)"
FIRN_PATH="$(nix --extra-experimental-features 'nix-command flakes' flake metadata --json "github:Youwes09/Firn/$FIRN_REV" \
    | python3 -c 'import json, sys; print(json.load(sys.stdin)["path"])')" \
    || die "could not resolve the pinned Firn revision (network?)"

log "Evaluating the platform module"
nix-instantiate --eval --strict --show-trace \
    --argstr nixpkgsPath "$NIXPKGS_PATH" --argstr firnPath "$FIRN_PATH" \
    "$SCRIPT_DIR/module-eval.nix"
