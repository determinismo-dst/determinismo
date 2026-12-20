# Running determinismo on Apple Silicon macOS

`determinismo` runs natively on Apple Silicon Macs using Apple's `Hypervisor.framework` (`HVF`) — the same CLI, explorer, tree search, fault injector, SanCov coverage, host-side Elle checker, DuckDB store, web UI (`serve`), `verify`, `causality`, `explain`, and `shrink` as Linux `x86_64` KVM.

## Prerequisites

- Apple Silicon Mac (macOS 15+ with `Hypervisor.framework` GICv3 support)
- Xcode Command Line Tools (`xcrun`, `codesign`)
- Zig (matching the repo's toolchain)
- Homebrew packages:
  ```sh
  brew install duckdb erofs-utils
  ```
- Optional:
  - Container runtime (`podman`, `docker`, or `nerdctl`) for `linux/arm64` OCI node images (`DETERMINISMO_CONTAINER_TOOL` defaults to `podman`)
  - Java + Clojure (`brew install openjdk clojure/tools/clojure`) if running Elle host checks (the native JVM `checkers/elle` service starts automatically on port `7700`)

## 1. Build determinismo + ARM64 guest runtime

```sh
zig build macos
```

This builds and installs:
- `zig-out/bin/determinismo` — native `aarch64-macos` binary linked against `Hypervisor.framework`, DuckDB, zstd, and WAMR, ad-hoc codesigned with `hvf/vmm/hvf.entitlements`.
- `zig-out/guest-arm64/` — all 17 ARM64 Linux guest runtime tools (`det-init` .. `det-sinks`), `libvoidstar.so`, and `libdeterminismo.so`.

## 2. Build the ARM64 guest kernel and initramfs (one-time)

**Guest kernel** (Linux 6.12 ARM64 with `patches/0005–0013`, `det_hvf` clock/timer/doorbell, `CONFIG_FTRACE`, `det_open`/`det_rename` tracepoints, and `CONFIG_FAIL_FUNCTION`):

Run `guest/kernel/arm64/build.sh` inside any ARM64 Debian 13 (`trixie`) Linux VM or container (e.g., Lima or Docker `--platform linux/arm64`):

```sh
guest/kernel/arm64/build.sh /output/dir
# produces /output/dir/Image
```

**Guest initramfs** (`base-arm64.cpio`):

```sh
# Fresh build using podman/docker/nerdctl (linux/arm64):
guest/kernel/arm64/build-initrd.sh .macos-hvf/base-arm64.cpio

# Or fast refresh of zig-out/guest-arm64/* from an existing base-arm64.cpio:
guest/kernel/arm64/build-initrd.sh --from-base .macos-hvf/base-arm64.cpio .macos-hvf/base-arm64.cpio
```

## 3. Workload binaries (`<program>` + `<program>.macos`)

Inside the VM, the guest runs `aarch64-linux-musl` ELF binaries. On macOS, `--describe` and host checks (such as Elle) run on the macOS host, so place a native macOS build alongside the guest binary with a `.macos` suffix:

```sh
# Guest binary (runs inside ARM64 Linux VM):
zig build my-workload -Dtarget=aarch64-linux-musl

# Host sibling (runs --describe and host checks natively on macOS):
zig build my-workload -Dtarget=native
cp zig-out/bin/my-workload /path/to/my-workload.macos
```

`determinismo` automatically pairs `<program>` with `<program>.macos` during `prepare`, `checks`, and `replays`.

If your OCI images are managed by Docker instead of Podman, set:

```sh
export DETERMINISMO_CONTAINER_TOOL=docker
```

## 4. Explore, serve, and analyze

```sh
# Start the web UI + API server:
./zig-out/bin/determinismo serve \
  --listen 127.0.0.1:8082 \
  --data ~/.determinismo-mac \
  --kernel .macos-hvf/Image \
  --initrd .macos-hvf/base-arm64.cpio \
  --memory-mib 1024

# Run a multi-worker exploration:
./zig-out/bin/determinismo explore \
  --data ~/.determinismo-mac \
  --kernel .macos-hvf/Image \
  --initrd .macos-hvf/base-arm64.cpio \
  --memory-mib 1024 \
  --program /path/to/my-workload \
  --scenario default \
  --seed 1 --jobs 4 --time-budget 30m

# Analyze any failing branch:
./zig-out/bin/determinismo causality ... --branch <N> --tape <tape> --property '<msg>'
./zig-out/bin/determinismo explain   ... --tape <tape> --property '<msg>'
./zig-out/bin/determinismo shrink    ... --tape <tape> --property '<msg>'
```

## Platform differences vs. Linux `x86_64` KVM

- **Guest architecture:** `linux/arm64` on Apple Silicon HVF vs. `linux/amd64` on Linux KVM. Tapes replay bit-for-bit on the same architecture, not across `x86_64` and `arm64`.
- **Preemption:** Linux KVM uses hardware PMU branch-counter interrupts to preempt even tight uninstrumented CPU loops. Apple Silicon HVF does not expose guest PMU interrupts, so virtual time advances on syscalls/MMIO/WFI/HVC (plus optional LLVM `det_branch_pass` instrumentation), and a 15-second spin watchdog catches un-preemptable tight loops cleanly as `.hung`.
- **Elle service:** On macOS, `sdk.elle.check` automatically builds and starts `checkers/elle` on the host JVM (`127.0.0.1:7700`) instead of launching a Podman container.
