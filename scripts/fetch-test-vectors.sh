#!/usr/bin/env bash
# Fetch the cbcl-rs test-vectors from codeberg into ./vendor/cbcl-rs.
#
# We don't vendor a copy of the JSON files into this repo — the
# Lean-verified oracle lives upstream and must stay authoritative.
# This script does a sparse, shallow clone pinned to a commit so the
# vectors are reproducible across checkouts.
#
# Usage:
#   ./scripts/fetch-test-vectors.sh          # fetch/refresh at PINNED_COMMIT
#   ./scripts/fetch-test-vectors.sh <sha>    # fetch at a specific sha
#
# After fetch, test-vectors are at:
#   vendor/cbcl-rs/test-vectors/messages/*.json
#   vendor/cbcl-rs/lean-cbcl/.lake/build/bin/cbcl-parse   (if you build it)

set -euo pipefail

# Bump this when you want to track a new upstream.
PINNED_COMMIT="${1:-c87e01ac26831faca6d74c316592f9606b0733d0}"

REPO_ROOT="$(cd "$(dirname "$0")/.." && pwd)"
VENDOR_DIR="$REPO_ROOT/vendor/cbcl-rs"
REMOTE_URL="${CBCL_RS_REMOTE:-https://codeberg.org/anuna/cbcl-rs.git}"

mkdir -p "$REPO_ROOT/vendor"

if [[ -d "$VENDOR_DIR/.git" ]]; then
    echo "→ updating existing vendor/cbcl-rs → $PINNED_COMMIT"
    git -C "$VENDOR_DIR" fetch --depth 1 origin "$PINNED_COMMIT"
    git -C "$VENDOR_DIR" checkout --detach "$PINNED_COMMIT"
else
    echo "→ cloning $REMOTE_URL → vendor/cbcl-rs @ $PINNED_COMMIT"
    git clone --depth 1 --no-checkout "$REMOTE_URL" "$VENDOR_DIR"
    git -C "$VENDOR_DIR" fetch --depth 1 origin "$PINNED_COMMIT"
    git -C "$VENDOR_DIR" checkout --detach "$PINNED_COMMIT"
fi

echo ""
echo "test-vectors available at:"
ls "$VENDOR_DIR/test-vectors/" | sed 's/^/  vendor\/cbcl-rs\/test-vectors\//'
