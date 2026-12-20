#!/usr/bin/env bash
# SPDX-License-Identifier: MIT
# Build a reproducible ARM64 Linux base initramfs (newc CPIO) for Apple Silicon HVF.
#
# Usage:
#   guest/kernel/arm64/build-initrd.sh [out.cpio]
#   guest/kernel/arm64/build-initrd.sh --from-base <existing.cpio> [out.cpio]
#
# By default, runs `zig build guest-arm64`, extracts static arm64 busybox + e2fsck +
# durable.blocks via a linux/arm64 Debian container ($DETERMINISMO_CONTAINER_TOOL,
# auto-detecting podman/docker/nerdctl), and packs a deterministic newc CPIO archive.
# With --from-base, reuses busybox/e2fsck/durable.blocks from an existing initrd
# while refreshing all 17 guest runtime binaries + shared libraries from zig-out/guest-arm64/.
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "$0")/../../.." && pwd)"
FROM_BASE=""
OUT="${REPO_ROOT}/.macos-hvf/base-arm64.cpio"

while [[ $# -gt 0 ]]; do
    case "$1" in
        --from-base) FROM_BASE="$2"; shift 2 ;;
        -o|--out) OUT="$2"; shift 2 ;;
        -h|--help)
            sed -n '2,14p' "$0" | sed 's/^# \{0,1\}//'
            exit 0
            ;;
        *) OUT="$1"; shift ;;
    esac
done

echo "[build-initrd] building ARM64 guest runtime (zig build guest-arm64)..."
(cd "$REPO_ROOT" && zig build guest-arm64)

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT
mkdir -p "$WORK/deps"

if [[ -n "$FROM_BASE" ]]; then
    echo "[build-initrd] extracting busybox, e2fsck, and durable.blocks from $FROM_BASE..."
    python3 - "$FROM_BASE" "$WORK/deps" << 'PY'
import os, sys

cpio_path, out_dir = sys.argv[1], sys.argv[2]
data = open(cpio_path, "rb").read()
pos = 0
applets = []
want = {
    "bin/busybox": "busybox",
    "sbin/e2fsck": "e2fsck",
    "opt/determinismo/durable.blocks": "durable.blocks",
    "opt/determinismo/lib/determinismo-coverage.jar": "determinismo-coverage.jar",
    "opt/determinismo/lib/libdeterminismo.json": "libdeterminismo.json",
}
while pos + 110 <= len(data):
    assert data[pos:pos+6] == b"070701", f"bad cpio magic at {pos}"
    mode = int(data[pos+14:pos+22], 16)
    filesize = int(data[pos+54:pos+62], 16)
    namesize = int(data[pos+94:pos+102], 16)
    name_start = pos + 110
    name = data[name_start:name_start+namesize-1].decode("utf-8", "replace").lstrip("./")
    data_start = (name_start + namesize + 3) & ~3
    payload = data[data_start:data_start+filesize]
    pos = (data_start + filesize + 3) & ~3
    if name == "TRAILER!!!":
        break
    if name in want:
        dst = os.path.join(out_dir, want[name])
        with open(dst, "wb") as f:
            f.write(payload)
        if name in ("bin/busybox", "sbin/e2fsck"):
            os.chmod(dst, 0o755)
    elif (mode & 0o170000) == 0o120000 and name.startswith("bin/") and payload == b"busybox":
        applets.append(name[len("bin/"):])

with open(os.path.join(out_dir, "applets.txt"), "w") as f:
    for a in sorted(set(applets)):
        f.write(a + "\n")
PY
else
    CT="${DETERMINISMO_CONTAINER_TOOL:-}"
    if [[ -z "$CT" ]]; then
        for cand in podman docker nerdctl; do
            if command -v "$cand" >/dev/null 2>&1; then
                CT="$cand"
                break
            fi
        done
    fi
    if [[ -z "$CT" ]]; then
        echo "[build-initrd] error: need podman, docker, or nerdctl (or pass --from-base <cpio>)" >&2
        exit 1
    fi
    echo "[build-initrd] fetching arm64 static busybox, e2fsck, and durable.blocks via $CT..."
    "$CT" run --rm --platform linux/arm64 -v "$WORK/deps:/out" debian:trixie-slim bash -euo pipefail -c '
        export DEBIAN_FRONTEND=noninteractive
        apt-get update -qq
        apt-get install -y -qq --no-install-recommends busybox-static e2fsck-static e2fsprogs >/dev/null
        cp /bin/busybox /out/busybox
        /bin/busybox --list > /out/applets.txt
        cp /sbin/e2fsck.static /out/e2fsck
        UUID="6465746d-696e-6973-6d6f-647572616265"
        E2FSPROGS_FAKE_TIME=1 mkfs.ext4 -q -F -b 4096 -U "$UUID" -J size=4 -i 8192 \
            -E "lazy_itable_init=1,lazy_journal_init=1,root_owner=0:0,hash_seed=$UUID" \
            /tmp/durable.ext4 65536k
        python3 - << "PY2"
import struct
raw = open("/tmp/durable.ext4", "rb").read()
with open("/out/durable.blocks", "wb") as out:
    out.write(struct.pack("<Q", len(raw)))
    zero = b"\x00" * 4096
    for idx in range(len(raw) // 4096):
        blk = raw[idx*4096:(idx+1)*4096]
        if blk != zero:
            out.write(struct.pack("<I", idx))
            out.write(blk)
PY2
    '
fi

mkdir -p "$(dirname "$OUT")"
echo "[build-initrd] packing reproducible newc CPIO -> $OUT..."
python3 - "$REPO_ROOT" "$WORK/deps" "$OUT" << 'PY'
import os, sys

repo, deps, out_path = sys.argv[1], sys.argv[2], sys.argv[3]
guest_bin = os.path.join(repo, "zig-out", "guest-arm64")

RUNTIME = [
    "det-init", "det-nodes", "det-composer", "det-faults", "det-agent",
    "det-stop-faults", "det-profile", "det-core", "det-podlogs", "det-sinks",
    "det-nrepl-relay", "det-runner", "det-assert", "det-egress", "det-ingress",
    "det-kubespec", "det-sdk",
]
DIRS = [
    "bin", "sbin", "etc", "proc", "sys", "dev", "run", "tmp", "det", "root",
    "opt", "opt/determinismo", "opt/determinismo/bin", "opt/determinismo/modules",
    "opt/determinismo/lib", "opt/determinismo/coverage", "opt/determinismo/records",
    "opt/determinismo/lib/python",
]

MODE_DIR = 0o040755
MODE_EXE = 0o100755
MODE_FILE = 0o100644
MODE_LINK = 0o120777

entries = []
for d in DIRS:
    entries.append((d, MODE_DIR, b""))

for name in RUNTIME:
    p = os.path.join(guest_bin, name)
    entries.append((f"opt/determinismo/bin/{name}", MODE_EXE, open(p, "rb").read()))

entries.append(("init", MODE_LINK, b"opt/determinismo/bin/det-init"))
entries.append(("opt/determinismo/lib/libvoidstar.so", MODE_FILE, open(os.path.join(guest_bin, "libvoidstar.so"), "rb").read()))
entries.append(("opt/determinismo/lib/libdeterminismo.so", MODE_FILE, open(os.path.join(guest_bin, "libdeterminismo.so"), "rb").read()))

for src, dst in [
    (os.path.join(repo, "sdk", "c", "determinismo.h"), "opt/determinismo/lib/libdeterminismo.h"),
    (os.path.join(repo, "sdk", "python", "determinismo.py"), "opt/determinismo/lib/python/determinismo.py"),
    (os.path.join(repo, "guest", "runtime", "python", "sitecustomize.py"), "opt/determinismo/lib/python/sitecustomize.py"),
]:
    if os.path.exists(src):
        entries.append((dst, MODE_FILE, open(src, "rb").read()))

for opt_name, dst in [
    ("determinismo-coverage.jar", "opt/determinismo/lib/determinismo-coverage.jar"),
    ("libdeterminismo.json", "opt/determinismo/lib/libdeterminismo.json"),
    ("durable.blocks", "opt/determinismo/durable.blocks"),
]:
    p = os.path.join(deps, opt_name)
    if os.path.exists(p):
        entries.append((dst, MODE_FILE, open(p, "rb").read()))

entries.append(("bin/busybox", MODE_EXE, open(os.path.join(deps, "busybox"), "rb").read()))
for applet in open(os.path.join(deps, "applets.txt")).read().splitlines():
    applet = applet.strip()
    if applet and applet != "busybox":
        entries.append((f"bin/{applet}", MODE_LINK, b"busybox"))

entries.append(("sbin/e2fsck", MODE_EXE, open(os.path.join(deps, "e2fsck"), "rb").read()))
entries.append(("etc/passwd", MODE_FILE, b"root:x:0:0:root:/root:/bin/sh\n"))
entries.append(("etc/group", MODE_FILE, b"root:x:0:\n"))

# Deduplicate by path (last wins) and sort deterministically.
by_path = {path: (mode, data) for path, mode, data in entries}
sorted_entries = sorted(by_path.items())

def pad4(n):
    return (4 - (n % 4)) % 4

out = bytearray()
ino = 1
for path, (mode, payload) in sorted_entries:
    name_bytes = path.encode("utf-8") + b"\x00"
    nlink = 2 if mode == MODE_DIR else 1
    hdr = (
        f"070701"
        f"{ino:08x}{mode:08x}{0:08x}{0:08x}"
        f"{nlink:08x}{0:08x}{len(payload):08x}"
        f"{0:08x}{0:08x}{0:08x}{0:08x}"
        f"{len(name_bytes):08x}{0:08x}"
    ).encode("ascii")
    out.extend(hdr)
    out.extend(name_bytes)
    out.extend(b"\x00" * pad4(len(hdr) + len(name_bytes)))
    out.extend(payload)
    out.extend(b"\x00" * pad4(len(payload)))
    ino += 1

trailer = b"TRAILER!!!\x00"
thdr = (
    f"070701{0:08x}{0:08x}{0:08x}{0:08x}"
    f"{1:08x}{0:08x}{0:08x}{0:08x}{0:08x}{0:08x}{0:08x}"
    f"{len(trailer):08x}{0:08x}"
).encode("ascii")
out.extend(thdr)
out.extend(trailer)
out.extend(b"\x00" * pad4(len(thdr) + len(trailer)))

with open(out_path, "wb") as f:
    f.write(out)
print(f"[build-initrd] wrote {out_path}: {len(sorted_entries)} entries, {len(out)} bytes")
PY
