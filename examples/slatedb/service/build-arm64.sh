#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Cross-compile slatedb-node for aarch64-unknown-linux-musl on macOS (or Linux)
# with full Rust SanCov trace-pc-guard coverage + DWARF debug info for determinismo.
set -euo pipefail

DIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "$DIR/../../.." && pwd)"
SLATEDB_SRC="${REPO_ROOT}/.macos-hvf/src/slatedb"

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
cat > "$WRAP/cxx" << 'EOF'
#!/bin/sh
args=""
for a in "$@"; do
    case "$a" in
        --target=*|-U_FORTIFY_SOURCE|-D_FORTIFY_SOURCE*) ;;
        *) args="$args \"$(printf '%s' "$a" | sed 's/"/\\"/g')\"" ;;
    esac
done
eval "exec zig c++ -target aarch64-linux-musl $args"
EOF
cat > "$WRAP/ar" << 'EOF'
#!/bin/sh
exec zig ar "$@"
EOF
chmod +x "$WRAP/cc" "$WRAP/cxx" "$WRAP/ar"

export CC_aarch64_unknown_linux_musl="$WRAP/cc"
export CXX_aarch64_unknown_linux_musl="$WRAP/cxx"
export AR_aarch64_unknown_linux_musl="$WRAP/ar"
export CARGO_TARGET_AARCH64_UNKNOWN_LINUX_MUSL_LINKER="$WRAP/cc"
export AWS_LC_SYS_NO_ASM=1
export AWS_LC_SYS_NO_JITTER_ENTROPY=1
export RUSTFLAGS="-C passes=sancov-module -C llvm-args=-sanitizer-coverage-level=3 -C llvm-args=-sanitizer-coverage-trace-pc-guard -C link-self-contained=no -C link-arg=-Wl,--build-id --remap-path-prefix=${SLATEDB_SRC}=/slatedb"

cd "$DIR"
cargo build --release --target aarch64-unknown-linux-musl
ls -lh target/aarch64-unknown-linux-musl/release/slatedb-node
