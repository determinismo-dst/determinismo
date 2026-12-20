#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Builds the ARM64 Linux 6.12 guest kernel Image for Apple Silicon Hypervisor.framework
# with all arch-independent determinismo patches (0005-0013), deterministic HVF clock/timer/idle
# drivers (det_hvf.c, arch_timer.h, timex.h, idle.c), and built-in /dev/determinismo (det_guest_arm64.c).
#
# Runs on an ARM64 Linux host or VM (e.g. Lima det-arm-probe) or x86_64 Linux with
# aarch64-linux-gnu- cross-compiler.
# Usage: guest/kernel/arm64/build.sh <out-dir>
set -euo pipefail
out=${1:?usage: $0 <out-dir>}
here=$(cd "$(dirname "$0")" && pwd)
patches_dir=$(cd "$here/../patches" && pwd)
version=6.12
tarball=/usr/src/linux-source-$version.tar.xz
debian_deb=linux-source-6.12_6.12.117-1_all.deb
debian_sha256=9141325315c7f1eca682113d185a8c77c82814aa6e32f7e127e61d6106403835

if [ ! -f "$tarball" ]; then
  if apt-cache show "linux-source-$version" >/dev/null 2>&1; then
    sudo DEBIAN_FRONTEND=noninteractive apt-get update -q
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -q \
      linux-source-$version build-essential bc bison flex libssl-dev libelf-dev python3
  else
    deb=$(mktemp --suffix=.deb)
    curl -fsSL -o "$deb" "https://deb.debian.org/debian/pool/main/l/linux/$debian_deb"
    echo "$debian_sha256  $deb" | sha256sum -c --status || { echo "error: $debian_deb sha256 mismatch" >&2; exit 1; }
    sudo dpkg -x "$deb" /
    rm -f "$deb"
  fi
fi

work=${DETERMINISMO_GUEST_KERNEL_ARM64:-$HOME/guest-kernel-arm64}
mkdir -p "$work" "$out"
tree="$work/linux-source-$version"

# Apply all arch-independent patches (0005-0013; 0001-0004 are x86-specific).
arch_patches=(
  0005-timens-realtime.patch
  0006-interleave-hook.patch
  0007-fatal-signal-namespace.patch
  0008-durability-hook.patch
  0009-rename-trace.patch
  0010-file-io-hook.patch
  0011-open-trace.patch
  0012-short-writes.patch
  0013-dm-delay-timers.patch
)
series=$(cd "$patches_dir" && sha256sum -- "${arch_patches[@]}")
applied=$(cat "$tree/.det-patches" 2>/dev/null || true)
if [ "$series" != "$applied" ] || [ ! -d "$tree" ]; then
  rm -rf "$tree"
  tar -xJf "$tarball" -C "$work"
  : > "$tree/.det-patches"
  cd "$tree"
  while read -r hash name; do
    patch -p1 -s --no-backup-if-mismatch < "$patches_dir/$name"
    echo "$hash  $name" >> .det-patches
  done <<< "$series"
else
  cd "$tree"
fi

# Install ARM64 HVF deterministic clock/timer, idle, arch_timer, timex, and built-in det_guest.
cp "$here/det_hvf.c" drivers/clocksource/det_hvf.c
grep -q 'det_hvf.o' drivers/clocksource/Makefile || echo 'obj-y += det_hvf.o' >> drivers/clocksource/Makefile

cp "$here/det_guest_arm64.c" drivers/misc/det_guest_arm64.c
grep -q 'det_guest_arm64.o' drivers/misc/Makefile || echo 'obj-y += det_guest_arm64.o' >> drivers/misc/Makefile

cp "$here/timex.h" arch/arm64/include/asm/timex.h
cp "$here/arch_timer.h" arch/arm64/include/asm/arch_timer.h
cp "$here/idle.c" arch/arm64/kernel/idle.c

# Configure
make_arch=(ARCH=arm64)
if [ "$(uname -m)" != "aarch64" ] && [ "$(uname -m)" != "arm64" ]; then
  make_arch+=(CROSS_COMPILE=aarch64-linux-gnu-)
fi
cp "$here/defconfig" .config
scripts/kconfig/merge_config.sh -m -O . .config "$here/determinismo-arm64.config" >/dev/null
make "${make_arch[@]}" -s olddefconfig

# Build Image
make "${make_arch[@]}" -s -j"$(nproc)" Image
cp arch/arm64/boot/Image "$out/Image"
ls -lh "$out/Image"
