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
  - Container runtime (`podman`, `docker`, or `nerdctl`) for `linux/arm64` OCI images and Dockerfiles (`determinismo` auto-detects `podman`, then `docker`, then `nerdctl`, or respects `DETERMINISMO_CONTAINER_TOOL`):
    ```sh
    brew install podman
    podman machine init --cpus 4 --memory 4096 --now
    ```
  - Java + Clojure (`brew install openjdk clojure/tools/clojure`) for Clojure workloads (`datalevin-test`, `datomic-test`, etc.) and host-side Elle checks (the native JVM `checkers/elle` service starts automatically on port `7700`)

## 1. Build determinismo + ARM64 guest runtime

```sh
zig build macos
```

This builds and installs:
- `zig-out/bin/determinismo` — native `aarch64-macos` binary linked against `Hypervisor.framework`, DuckDB, zstd, and WAMR, ad-hoc codesigned with `hvf/vmm/hvf.entitlements`.
- `zig-out/bin/libdeterminismo.dylib` (+ `.json` and `.h`) — native macOS FFI library for Clojure and jank workloads' host `--describe` / `--check` calls.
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

## 3. Build workloads (same command as Linux)

In `determinismo`, `determinismo-workloads`, and `determinismo-examples`, building any workload on macOS uses the exact same command as Linux:

```sh
zig build bank-test       # or: zig build workloads
```

On macOS hosts, `build.zig` automatically emits:
- `zig-out/bin/<workload>` — the `aarch64-linux-musl` ELF binary that runs inside the ARM64 Linux VM.
- `zig-out/bin/<workload>.macos` — the native `aarch64-macos` host sibling used by `--describe` and host-side checks (such as Elle).

Clojure workloads (e.g. `datalevin-test`, `datomic-test`) are packed into a single executable script that works on both Linux and macOS using `libdeterminismo.dylib`.

`determinismo` automatically pairs `<program>` with `<program>.macos` during `prepare`, `checks`, and `replays` — pass `--program zig-out/bin/<workload>` just like on Linux.

To override the detected container tool, set `DETERMINISMO_CONTAINER_TOOL=docker` (or `podman` / `nerdctl`).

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
