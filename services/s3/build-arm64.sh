#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Cross-compile determinismo-s3 for aarch64-unknown-linux-musl on macOS (or Linux)
# using zig cc / zig ld.lld (no Docker required).
#
# Usage:
#   ./services/s3/build-arm64.sh
#   COVERAGE=1 ./services/s3/build-arm64.sh
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd -P)"
WRAP="${DIR}/target/.zig-wrap"
mkdir -p "$WRAP"

cat > "$WRAP/cc" << 'EOF'
#!/bin/sh
args=""
for a in "$@"; do
    case "$a" in
        --target=*|-U_FORTIFY_SOURCE|-D_FORTIFY_SOURCE*) ;;
        *) args="$args \"$(printf '%s' "$a" | sed 's/"/\\"/g')\"" ;;
    esac
done
eval "exec zig cc -target aarch64-linux-musl $args"
EOF
cat > "$WRAP/ar" << 'EOF'
#!/bin/sh
exec zig ar "$@"
EOF
cat > "$WRAP/ld" << 'EOF'
#!/bin/sh
if [ "${1:-}" = "-flavor" ]; then shift 2; fi
exec zig ld.lld "$@"
EOF
chmod +x "$WRAP/cc" "$WRAP/ar" "$WRAP/ld"

export CC_aarch64_unknown_linux_musl="$WRAP/cc"
export AR_aarch64_unknown_linux_musl="$WRAP/ar"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$WRAP/ld"

FEATURES=""
RUSTFLAGS_EXTRA="-C linker-flavor=ld.lld"
if [ "${COVERAGE:-0}" = "1" ]; then
    FEATURES="--features coverage"
    RUSTFLAGS_EXTRA="$RUSTFLAGS_EXTRA -C passes=sancov-module -C llvm-args=-sanitizer-coverage-level=3 -C llvm-args=-sanitizer-coverage-trace-pc-guard -C dwarf-version=5 -C link-arg=--build-id --remap-path-prefix=${DIR}=/src/determinismo-s3"
fi
export RUSTFLAGS="$RUSTFLAGS_EXTRA"

cd "$DIR"
cargo build --release --target aarch64-unknown-linux-musl $FEATURES
ls -lh "${DIR}/target/aarch64-unknown-linux-musl/release/determinismo-s3"
