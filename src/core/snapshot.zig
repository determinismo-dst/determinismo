// SPDX-License-Identifier: MIT
//! A frozen machine (ARCHITECTURE.md §8): guest memory in a memfd nobody writes to any more, the
//! vCPU and interrupt-controller state KVM hands out, and the VMM's device and decision state.
//! Branches map the memory copy-on-write and restore the rest, so starting a timeline from a
//! snapshot costs a few milliseconds instead of a boot.
const std = @import("std");
const linux = if (@import("builtin").os.tag == .linux) std.os.linux else @import("os_compat");
const assert = std.debug.assert;
const kvm = @import("kvm.zig");
const hvf = @import("hvf.zig");
const VM = @import("vm.zig");

pub const msr_count_max = 512;

memory_fd: linux.fd_t,
memory_size: u64,
/// The root's memory (`root`) where this snapshot holds only the pages that differ from it: its
/// memory_fd then has data at those pages alone (zeros written where the root's were not), a
/// hole where the page is the root's. -1: memory_fd holds every page. A tree's nodes are made
/// so (memory_differences): ParadeDB's run 2096 held six nodes of 18.4 GiB each that differed
/// from its setup in 0.36 GiB (94,514 pages), 132 GiB where 24 would do, and its generation 1
/// made no returns for it ("the run's nodes held half the host's memory").
base_fd: linux.fd_t = -1,
/// A tree's root (its setup, or the snapshot it branches from), held for the whole run: its
/// branches, and branches of the nodes over it, capture only what differs from it.
root: bool = false,
regs: kvm.Regs,
sregs: kvm.Sregs,
xsave: kvm.Xsave,
xcrs: kvm.Xcrs,
lapic: kvm.LapicState,
vcpu_events: kvm.VcpuEvents,
mp_state: u32,
debugregs: kvm.Debugregs,
msrs: kvm.Msrs(msr_count_max),
irqchips: [3]kvm.Irqchip,
/// Virtual time and branch count at the snapshot; restored VMs continue from them.
tsc: u64,
branches: u64,
/// The guest's XINUSE at the snapshot (KVM's record of it: XSAVE shows it to the guest, and
/// the XSAVE state saved here may have lost bits of it to the host's own save).
xinuse: u64,
serial: @FieldType(VM, "serial"),
rtc: @FieldType(VM, "rtc"),
pit: @FieldType(VM, "pit"),
blocks: @FieldType(VM, "blocks"),
block_count: u32,
decisions: @FieldType(VM, "decisions"),
events: @FieldType(VM, "events"),
/// The number the machine's next ingress connection takes (VM.ingress_next): the history's, as
/// events are. A session resumed from a snapshot inside another's numbered its first connection
/// 1 again, beside that session's connection 1 still held by the guest's relay (whose process
/// then read the new one's bytes): a checkpoint taken with an editor connected.
ingress_next: u32,
/// The CPU modulation at the snapshot, its owed time included: a holder's replay goes on with
/// it (VM.Options.from_hold); nodes and branches start over.
modulation: ?VM.Modulation,
hvf_state: if (hvf.enabled) hvf.SnapshotState else void = if (hvf.enabled) .{} else {},

const Snapshot = @This();

/// Freezes `vm`: it must never run again, since branches share its memory.
pub fn take(snapshot: *Snapshot, vm: *VM) !void {
    assert(vm.deterministic);
    assert(!vm.frozen);
    try complete_pending_io(vm);
    if (vm.target_branches != 0) try vm.target_set(0); // Branches re-arm their own timer.
    try snapshot.state_save(vm, vm.memory_fd);
    vm.frozen = true;
    if (hvf.enabled) vm.hvfClose();
}

/// Everything but memory of a running VM paused at a hold point, which then goes on: the state a
/// replay stopped at that moment would be frozen in (its console flushed as a run's end does).
/// The memory is copied later from a copy-on-write fork of the process (main.zig's holders).
pub fn capture(snapshot: *Snapshot, vm: *VM) !void {
    assert(vm.deterministic);
    assert(!vm.frozen);
    assert(vm.target_branches == 0); // Paused at a hold point: no stop armed.
    // As `take` does: an entry that runs nothing settles what KVM keeps lazily (its segment
    // cache, a pending event's fields, some MSRs), which its GETs report otherwise unsettled.
    // The run goes on as it would have: its next entry settles them the same way.
    try complete_pending_io(vm);
    try snapshot.state_save(vm, -1);
    snapshot.serial.output_count = 0;
}

/// A fast VM's machine, paused at its first vCPU's exit with the others offline in the guest
/// (`det:explore-here`, docs/DEVELOPING.md), as a deterministic machine's snapshot: its virtual
/// time the guest's TSC, its XINUSE the XSAVE header's XSTATE_BV, its PIT the VMM's (host time
/// until now, virtual from here), its branches the clock's. The memory is the caller's to write
/// (disk_save, from the paused VM's own).
pub fn capture_fast(snapshot: *Snapshot, vm: *VM) !void {
    assert(vm.fast and !vm.deterministic);
    assert(!vm.frozen);
    try complete_pending_io(vm);
    var tsc: kvm.Msrs(1) = .{ .count = 1, .entries = .{.{ .index = 0x10, .data = 0 }} };
    if (try kvm.ioctl(vm.vcpu_fd, kvm.GET_MSRS, @intFromPtr(&tsc)) != 1) return error.TscUnreadable;
    // Its branches as if it had run deterministically to that clock (tsc_per_branch to a
    // branch): moments count from there.
    const branches = @max(1, tsc.entries[0].data / vm.tsc_per_branch);
    try snapshot.state_save_at(vm, -1, .{ .tsc = tsc.entries[0].data, .branches = branches, .xinuse = 0, .modulation = null });
    const header = std.mem.sliceAsBytes(&snapshot.xsave.region)[512..520];
    snapshot.xinuse = std.mem.readInt(u64, header, .little);
    snapshot.serial.output_count = 0;
}

const Clock = struct { tsc: u64, branches: u64, xinuse: u64, modulation: ?VM.Modulation };

fn state_save(snapshot: *Snapshot, vm: *VM, memory_fd: linux.fd_t) !void {
    const state = try vm.det_state();
    try snapshot.state_save_at(vm, memory_fd, .{
        .tsc = state.tsc,
        .branches = vm.branches_offset + state.branches,
        .xinuse = state.xinuse,
        .modulation = if (vm.modulation) |m| m.rebased(state.branches, vm.tsc_per_branch) else null,
    });
}

fn state_save_at(snapshot: *Snapshot, vm: *VM, memory_fd: linux.fd_t, clock: Clock) !void {
    snapshot.* = .{
        .memory_fd = memory_fd,
        .memory_size = vm.memory.len,
        .regs = undefined,
        .sregs = undefined,
        .xsave = undefined,
        .xcrs = undefined,
        .lapic = undefined,
        .vcpu_events = undefined,
        .mp_state = undefined,
        .debugregs = undefined,
        .msrs = undefined,
        .irqchips = undefined,
        .tsc = clock.tsc,
        .branches = clock.branches,
        .xinuse = clock.xinuse,
        .serial = vm.serial,
        .rtc = vm.rtc,
        .pit = vm.pit,
        .blocks = vm.blocks,
        .block_count = vm.block_count,
        .decisions = vm.decisions,
        .events = vm.events,
        .ingress_next = vm.ingress_next,
        .modulation = clock.modulation,
    };
    if (hvf.enabled) {
        try vm.hvfSaveState(&snapshot.hvf_state);
        return;
    }
    try save_vcpu(snapshot, vm.vcpu_fd);
    try save_msrs(snapshot, vm);
    for (&snapshot.irqchips, 0..) |*chip, index| {
        chip.* = .{ .chip_id = @intCast(index), .chip = undefined };
        _ = try kvm.ioctl(vm.vm_fd, kvm.GET_IRQCHIP, @intFromPtr(chip));
    }
    assert(snapshot.msrs.count > 0);
}

/// A captured snapshot's memory: a copy of `memory` (this process's copy-on-write view of the
/// VM's) in a memfd of its own; over the root (`over_root`: `backing_fd` is the tree's root),
/// only the pages that differ from it.
pub fn capture_memory(
    snapshot: *Snapshot,
    memory: []align(std.heap.page_size_min) u8,
    backing_fd: linux.fd_t,
    over_root: bool,
) !void {
    assert(snapshot.memory_fd == -1);
    assert(memory.len == snapshot.memory_size);
    if (over_root) {
        snapshot.memory_fd = try memory_differences(memory, backing_fd);
        snapshot.base_fd = backing_fd;
    } else snapshot.memory_fd = try memory_copy(memory, backing_fd);
}

/// Freezes a branch: its memory is a private copy-on-write mapping, so it is first copied into a
/// memfd of its own. Only resident pages that are not all zeros are copied (mincore), so memory
/// the guest never touched costs nothing; over the tree's root, only the pages that differ.
pub fn take_copy(snapshot: *Snapshot, vm: *VM) !void {
    assert(!vm.memory_fd_owned); // A branch: its memory belongs to the parent snapshot.
    const backing = vm.memory_fd;
    const fd = if (vm.memory_over_root)
        try memory_differences(vm.memory, backing)
    else
        try memory_copy(vm.memory, backing);
    vm.memory_fd = fd;
    vm.memory_fd_owned = true;
    try snapshot.take(vm);
    assert(snapshot.memory_fd == fd);
    if (vm.memory_over_root) snapshot.base_fd = backing;
}

/// The memfd a branch maps copy-on-write: the root's where this snapshot holds its differences
/// alone (overlay_apply then writes them in).
pub fn map_fd(snapshot: *const Snapshot) linux.fd_t {
    return if (snapshot.base_fd >= 0) snapshot.base_fd else snapshot.memory_fd;
}

/// A branch's memory (`memory`, the root's mapped copy-on-write: map_fd) made this snapshot's:
/// its pages that differ from the root's read in (each a private copy of the branch's).
pub fn overlay_apply(snapshot: *const Snapshot, memory: []align(std.heap.page_size_min) u8) !void {
    if (snapshot.base_fd < 0) return;
    assert(memory.len == snapshot.memory_size);
    if (macos_overlay) return overlay_apply_packed(snapshot.memory_fd, memory);
    var offset: u64 = 0;
    while (offset < memory.len) {
        const data = linux.lseek(snapshot.memory_fd, @intCast(offset), seek_data);
        if (linux.errno(data) == .NXIO) break; // No data past it.
        if (linux.errno(data) != .SUCCESS) return error.Seek;
        const hole = linux.lseek(snapshot.memory_fd, @intCast(data), seek_hole);
        if (linux.errno(hole) != .SUCCESS) return error.Seek;
        const end = @min(hole, memory.len);
        try pread_all(snapshot.memory_fd, memory[data..end], data);
        offset = end;
    }
}

/// `buffer.len` bytes of this snapshot's memory at `offset` (a page multiple, or within a page):
/// its own pages, the root's where it holds none. For reading it whole (a verification), never a
/// branch's way to it (map_fd, overlay_apply).
pub fn memory_read(snapshot: *const Snapshot, buffer: []u8, offset: u64) !void {
    if (snapshot.base_fd < 0) return pread_all(snapshot.memory_fd, buffer, offset);
    try pread_all(snapshot.base_fd, buffer, offset);
    if (macos_overlay) return memory_read_packed(snapshot.memory_fd, buffer, offset);
    const end = offset + buffer.len;
    var at = offset;
    while (at < end) {
        const data = linux.lseek(snapshot.memory_fd, @intCast(at), seek_data);
        if (linux.errno(data) == .NXIO) break;
        if (linux.errno(data) != .SUCCESS) return error.Seek;
        if (data >= end) break;
        const hole = linux.lseek(snapshot.memory_fd, @intCast(data), seek_hole);
        if (linux.errno(hole) != .SUCCESS) return error.Seek;
        const stop = @min(hole, end);
        try pread_all(snapshot.memory_fd, buffer[data - offset .. stop - offset], data);
        at = stop;
    }
}

const seek_data: usize = if (@import("builtin").os.tag == .macos) 4 else 3;
const seek_hole: usize = if (@import("builtin").os.tag == .macos) 3 else 4;

/// On macOS, memfd_create is backed by an unlinked APFS file, and APFS coalesces small unwritten
/// holes between sparse pwrites into allocated zero-filled extents: SEEK_DATA then reports
/// untouched root pages as zero-filled data and corrupts restored VMs. Store overlay diffs as
/// packed (page_index, page_bytes) records read purely via pread_all: no sparse-file dependence,
/// no APFS extent bloat, and safe across concurrent forked workers sharing snapshot.memory_fd.
const macos_overlay = @import("builtin").os.tag == .macos;
const overlay_magic: u64 = 0x4445545f4f564c31;
const overlay_batch_entries = 64;

const OverlayHeader = extern struct {
    magic: u64 = overlay_magic,
    page_size: u64 = page_size,
    page_count: u64 = 0,
};

const OverlayEntry = extern struct {
    page_index: u64,
    data: [page_size]u8,
};

fn overlay_create() !linux.fd_t {
    const created = linux.memfd_create("guest-ram-overlay", 0);
    if (linux.errno(created) != .SUCCESS) return error.Memfd;
    const fd: linux.fd_t = @intCast(created);
    errdefer _ = linux.close(fd);
    const header: OverlayHeader = .{};
    try pwrite_all(fd, std.mem.asBytes(&header), 0);
    return fd;
}

fn overlay_finish(fd: linux.fd_t, page_count: u64) !void {
    const header: OverlayHeader = .{ .page_count = page_count };
    try pwrite_all(fd, std.mem.asBytes(&header), 0);
}

fn overlay_read_header(fd: linux.fd_t) !OverlayHeader {
    var header: OverlayHeader = undefined;
    try pread_all(fd, std.mem.asBytes(&header), 0);
    if (header.magic != overlay_magic or header.page_size != page_size) return error.NotASnapshot;
    return header;
}

fn overlay_apply_packed(fd: linux.fd_t, memory: []align(page_size) u8) !void {
    const header = try overlay_read_header(fd);
    if (header.page_count == 0) return;
    const batch = try std.heap.page_allocator.alloc(OverlayEntry, overlay_batch_entries);
    defer std.heap.page_allocator.free(batch);
    const total_pages = memory.len / page_size;
    var done: u64 = 0;
    while (done < header.page_count) {
        const count: usize = @intCast(@min(batch.len, header.page_count - done));
        const file_off = @sizeOf(OverlayHeader) + done * @sizeOf(OverlayEntry);
        try pread_all(fd, std.mem.sliceAsBytes(batch[0..count]), file_off);
        for (batch[0..count]) |*entry| {
            if (entry.page_index >= total_pages) return error.SnapshotTruncated;
            @memcpy(memory[@as(usize, @intCast(entry.page_index)) * page_size ..][0..page_size], &entry.data);
        }
        done += count;
    }
}

fn memory_read_packed(fd: linux.fd_t, buffer: []u8, offset: u64) !void {
    const header = try overlay_read_header(fd);
    if (header.page_count == 0 or buffer.len == 0) return;
    const batch = try std.heap.page_allocator.alloc(OverlayEntry, overlay_batch_entries);
    defer std.heap.page_allocator.free(batch);
    const end = offset + buffer.len;
    var done: u64 = 0;
    while (done < header.page_count) {
        const count: usize = @intCast(@min(batch.len, header.page_count - done));
        const file_off = @sizeOf(OverlayHeader) + done * @sizeOf(OverlayEntry);
        try pread_all(fd, std.mem.sliceAsBytes(batch[0..count]), file_off);
        for (batch[0..count]) |*entry| {
            const pstart = entry.page_index * page_size;
            const pend = pstart + page_size;
            if (pend <= offset or pstart >= end) continue;
            const lo = @max(offset, pstart);
            const hi = @min(end, pend);
            @memcpy(
                buffer[@intCast(lo - offset) .. @intCast(hi - offset)],
                entry.data[@intCast(lo - pstart) .. @intCast(hi - pstart)],
            );
        }
        done += count;
    }
}

fn memory_differences_packed(memory: []align(page_size) u8, base_fd: linux.fd_t) !linux.fd_t {
    const fd = try overlay_create();
    errdefer _ = linux.close(fd);
    const read_pages = 128;
    const root_chunk = try std.heap.page_allocator.alloc(u8, read_pages * page_size);
    defer std.heap.page_allocator.free(root_chunk);
    const out_batch = try std.heap.page_allocator.alloc(OverlayEntry, overlay_batch_entries);
    defer std.heap.page_allocator.free(out_batch);
    var out_used: usize = 0;
    var written_count: u64 = 0;
    const pages = memory.len / page_size;
    var page_idx: usize = 0;
    while (page_idx < pages) {
        const count = @min(read_pages, pages - page_idx);
        const bytes_len = count * page_size;
        try pread_all(base_fd, root_chunk[0..bytes_len], page_idx * page_size);
        for (0..count) |i| {
            const at = page_idx + i;
            const mine = memory[at * page_size ..][0..page_size];
            const root_bytes = root_chunk[i * page_size ..][0..page_size];
            if (std.mem.eql(u8, mine, root_bytes)) continue;
            out_batch[out_used] = .{ .page_index = at, .data = mine.* };
            out_used += 1;
            if (out_used == out_batch.len) {
                const off = @sizeOf(OverlayHeader) + written_count * @sizeOf(OverlayEntry);
                try pwrite_all(fd, std.mem.sliceAsBytes(out_batch[0..out_used]), off);
                written_count += out_used;
                out_used = 0;
            }
        }
        page_idx += count;
    }
    if (out_used > 0) {
        const off = @sizeOf(OverlayHeader) + written_count * @sizeOf(OverlayEntry);
        try pwrite_all(fd, std.mem.sliceAsBytes(out_batch[0..out_used]), off);
        written_count += out_used;
    }
    try overlay_finish(fd, written_count);
    return fd;
}

/// The pages of `memory` (a branch's copy-on-write view of the root's memfd `base_fd`) that differ
/// from the root's, in a memfd of their own (zeros written where the root's page was not): those
/// this process holds anonymously (/proc/self/pagemap: present and not the file's, or swapped
/// out), each compared with the root's. A page mapped from the file is the root's.
fn memory_differences(memory: []align(std.heap.page_size_min) u8, base_fd: linux.fd_t) !linux.fd_t {
    const page = std.heap.page_size_min;
    assert(memory.len % page == 0);
    assert(base_fd >= 0);
    if (macos_overlay) return memory_differences_packed(memory, base_fd);
    const fd = try memfd(memory.len);
    errdefer _ = linux.close(fd);
    const opened = linux.open("/proc/self/pagemap", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return error.Pagemap;
    const pagemap: linux.fd_t = @intCast(opened);
    defer _ = linux.close(pagemap);
    const present: u64 = 1 << 63;
    const swapped: u64 = 1 << 62;
    const file: u64 = 1 << 61;
    const pages = memory.len / page;
    const first = @intFromPtr(memory.ptr) / page;
    var entries: [Candidates.entries_per_read]u64 = undefined;
    var root_page: [page]u8 align(page) = undefined;
    var index: usize = 0;
    while (index < pages) {
        const count = @min(entries.len, pages - index);
        const bytes = std.mem.sliceAsBytes(entries[0..count]);
        const read = linux.pread(pagemap, bytes.ptr, bytes.len, @intCast((first + index) * @sizeOf(u64)));
        if (linux.errno(read) != .SUCCESS or read != bytes.len) return error.Pagemap;
        for (entries[0..count], index..) |entry, at| {
            const anonymous = (entry & present != 0 and entry & file == 0) or entry & swapped != 0;
            if (!anonymous) continue;
            const offset = at * page;
            const mine = memory[offset..][0..page];
            try pread_all(base_fd, &root_page, offset);
            if (std.mem.eql(u8, mine, &root_page)) continue; // Written again as it was.
            const written = linux.pwrite(fd, mine.ptr, page, @intCast(offset));
            if (linux.errno(written) != .SUCCESS or written != page) return error.Write;
        }
        index += count;
    }
    return fd;
}

test "a branch of the root captures only the pages that differ from it, and a branch of that is the same memory" {
    const page = std.heap.page_size_min;
    const pages = 64;
    // The root: pages 0..31 written (each its own byte), 32..63 never.
    const root = try memfd(pages * page);
    defer _ = linux.close(root);
    var fill: [page]u8 = undefined;
    for (0..32) |index| {
        @memset(&fill, @intCast(index + 1));
        try std.testing.expectEqual(@as(usize, page), linux.pwrite(root, &fill, page, @intCast(index * page)));
    }
    const map = struct {
        fn private(fd: linux.fd_t) ![]align(page) u8 {
            const address = linux.mmap(null, pages * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE }, fd, 0);
            if (linux.errno(address) != .SUCCESS) return error.Map;
            return @as([*]align(page) u8, @ptrFromInt(address))[0 .. pages * page];
        }
    };
    const branch = try map.private(root);
    defer _ = linux.munmap(branch.ptr, branch.len);
    var reads: u64 = 0;
    for (0..pages) |index| reads +%= branch[index * page]; // Every page read: the root's, mapped.
    branch[3 * page + 7] = 0xaa; // Changed.
    @memset(branch[5 * page ..][0..page], 0); // Zeros where the root's were not.
    branch[9 * page] = 10; // Written again as it was (page 9 holds 10s).
    branch[40 * page + 1] = 0xbb; // Where the root has nothing.
    var snapshot: Snapshot = undefined;
    snapshot.memory_fd = -1;
    snapshot.memory_size = branch.len;
    try snapshot.capture_memory(branch, root, true);
    defer _ = linux.close(snapshot.memory_fd);
    try std.testing.expectEqual(root, snapshot.base_fd);
    // Its memfd holds three pages, the ones that differ (plus header block on macOS packed format).
    var stat: linux.Statx = undefined;
    try std.testing.expect(linux.errno(linux.statx(snapshot.memory_fd, "", linux.AT.EMPTY_PATH, .{ .BLOCKS = true }, &stat)) == .SUCCESS);
    if (macos_overlay) {
        try std.testing.expect(stat.blocks * 512 >= 3 * page and stat.blocks * 512 <= 4 * page);
    } else {
        try std.testing.expectEqual(@as(u64, 3 * page), stat.blocks * 512);
    }
    // Read whole, and as a branch of it maps it: the branch's memory.
    const whole = try std.testing.allocator.alloc(u8, branch.len);
    defer std.testing.allocator.free(whole);
    try snapshot.memory_read(whole, 0);
    try std.testing.expectEqualSlices(u8, branch, whole);
    const again = try map.private(snapshot.map_fd());
    defer _ = linux.munmap(again.ptr, again.len);
    try snapshot.overlay_apply(again);
    try std.testing.expectEqualSlices(u8, branch, again);
    // Read in a part across a page with differences and one without.
    var part: [2 * page]u8 = undefined;
    try snapshot.memory_read(&part, 4 * page);
    try std.testing.expectEqualSlices(u8, branch[4 * page ..][0 .. 2 * page], &part);
}

test "overlay diffs preserve unchanged root pages across dense sparse writes and concurrent workers" {
    const page = std.heap.page_size_min;
    const pages = 4096;
    const root = try memfd(pages * page);
    defer _ = linux.close(root);
    // Fill root with non-zero page-identifying bytes so any zeroed-out hole is caught immediately.
    const fill_chunk = try std.heap.page_allocator.alloc(u8, 128 * page);
    defer std.heap.page_allocator.free(fill_chunk);
    var p: usize = 0;
    while (p < pages) : (p += 128) {
        for (0..128) |i| {
            @memset(fill_chunk[i * page ..][0..page], @intCast(((p + i) % 251) + 1));
        }
        try pwrite_all(root, fill_chunk, p * page);
    }
    const addr = linux.mmap(null, pages * page, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE }, root, 0);
    try std.testing.expect(linux.errno(addr) == .SUCCESS);
    const branch = @as([*]align(page) u8, @ptrFromInt(addr))[0 .. pages * page];
    defer _ = linux.munmap(branch.ptr, branch.len);
    // Dense sparse pattern (every 3rd page modified, every 9th zeroed) triggers APFS hole merging.
    var i: usize = 0;
    while (i < pages) : (i += 3) {
        if (i % 9 == 0) {
            @memset(branch[i * page ..][0..page], 0);
        } else {
            @memset(branch[i * page ..][0..page], 0xee);
            branch[i * page + 17] = @truncate(i);
        }
    }
    var snapshot: Snapshot = undefined;
    snapshot.memory_fd = -1;
    snapshot.memory_size = branch.len;
    try snapshot.capture_memory(branch, root, true);
    defer _ = linux.close(snapshot.memory_fd);
    // Fork 4 concurrent workers applying the same shared overlay fd over root.
    var pids: [4]linux.pid_t = undefined;
    for (&pids) |*pid_out| {
        const pid = linux.fork();
        try std.testing.expect(linux.errno(pid) == .SUCCESS);
        if (pid == 0) {
            const child_addr = linux.mmap(
                null,
                branch.len,
                .{ .READ = true, .WRITE = true },
                .{ .TYPE = .PRIVATE },
                snapshot.map_fd(),
                0,
            );
            if (linux.errno(child_addr) != .SUCCESS) linux.exit_group(2);
            const child_mem = @as([*]align(page) u8, @ptrFromInt(child_addr))[0..branch.len];
            snapshot.overlay_apply(child_mem) catch linux.exit_group(3);
            if (!std.mem.eql(u8, branch, child_mem)) linux.exit_group(4);
            linux.exit_group(0);
        }
        pid_out.* = @intCast(pid);
    }
    for (pids) |pid| {
        var status: i32 = 0;
        _ = linux.waitpid(pid, &status, 0);
        try std.testing.expectEqual(@as(i32, 0), status);
    }
    // Also verify memory_read across boundary pages.
    var slice: [4 * page]u8 = undefined;
    try snapshot.memory_read(&slice, 2 * page + 123);
    try std.testing.expectEqualSlices(u8, branch[2 * page + 123 ..][0 .. 4 * page], &slice);
}

const chunk_pages = 4096;

/// A copy of `memory` (mapped from the memfd `backing_fd`, shared or copy-on-write) in a memfd
/// of its own: the pages that may hold data (Candidates), those not all zeros.
fn memory_copy(memory: []align(std.heap.page_size_min) u8, backing_fd: linux.fd_t) !linux.fd_t {
    const page = std.heap.page_size_min;
    assert(memory.len % page == 0);
    const fd = try memfd(memory.len);
    var candidates = try Candidates.init(memory, backing_fd);
    defer candidates.deinit();
    for (0..memory.len / page) |index| {
        if (!candidates.has(index)) continue;
        const bytes = memory[index * page ..][0..page];
        if (std.mem.allEqual(u8, bytes, 0)) continue; // A fresh memfd reads as zeros.
        const position: i64 = @intCast(index * page);
        const written = linux.pwrite(fd, bytes.ptr, page, position);
        if (linux.errno(written) != .SUCCESS or written != page) return error.Write;
    }
    return fd;
}

/// The pages of `memory` (a VM's, or a copy-on-write view of one) that may hold data: those
/// mapped in this process, resident or swapped out (/proc/self/pagemap), and those the memfd
/// behind it holds (SEEK_DATA: a swapped-out page of a memfd counts as data). Residency alone
/// (mincore) missed swapped-out pages, which copies then took for zeros: under the host's memory
/// pressure, nodes unlike the ones a replay makes. Without pagemap, every page.
pub const Candidates = struct {
    bits: []u64,

    const present: u64 = 1 << 63;
    const swapped: u64 = 1 << 62;
    const entries_per_read = 4096;

    pub fn init(memory: []align(page_size) const u8, backing_fd: linux.fd_t) !Candidates {
        const pages = memory.len / page_size;
        const bits = try std.heap.page_allocator.alloc(u64, @divCeil(pages, 64));
        @memset(bits, 0);
        var candidates: Candidates = .{ .bits = bits };
        const opened = linux.open("/proc/self/pagemap", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(opened) != .SUCCESS) {
            @memset(bits, std.math.maxInt(u64));
            return candidates;
        }
        const pagemap: linux.fd_t = @intCast(opened);
        defer _ = linux.close(pagemap);
        const first = @intFromPtr(memory.ptr) / page_size;
        var entries: [entries_per_read]u64 = undefined;
        var page: usize = 0;
        while (page < pages) {
            const count = @min(entries_per_read, pages - page);
            const bytes = std.mem.sliceAsBytes(entries[0..count]);
            const read = linux.pread(pagemap, bytes.ptr, bytes.len, @intCast((first + page) * @sizeOf(u64)));
            if (linux.errno(read) != .SUCCESS or read != bytes.len) {
                @memset(bits, std.math.maxInt(u64));
                return candidates;
            }
            for (entries[0..count], page..) |entry, index| {
                if (entry & (present | swapped) != 0) candidates.set(index);
            }
            page += count;
        }
        if (backing_fd >= 0) {
            var offset: i64 = 0;
            while (offset < memory.len) {
                const data = linux.lseek(backing_fd, offset, seek_data);
                if (linux.errno(data) != .SUCCESS) break; // ENXIO: no data past it.
                const hole = linux.lseek(backing_fd, @intCast(data), seek_hole);
                if (linux.errno(hole) != .SUCCESS) break;
                const end = @min(hole, memory.len);
                for (data / page_size..@divCeil(end, page_size)) |index| candidates.set(index);
                offset = @intCast(hole);
            }
        }
        return candidates;
    }

    pub fn deinit(candidates: *Candidates) void {
        std.heap.page_allocator.free(candidates.bits);
        candidates.* = undefined;
    }

    fn set(candidates: *Candidates, index: usize) void {
        candidates.bits[index / 64] |= @as(u64, 1) << @intCast(index % 64);
    }

    pub fn has(candidates: *const Candidates, index: usize) bool {
        return candidates.bits[index / 64] & (@as(u64, 1) << @intCast(index % 64)) != 0;
    }
};

fn memfd(size: u64) !linux.fd_t {
    const created = linux.memfd_create("guest-ram-branch", 0);
    if (linux.errno(created) != .SUCCESS) return error.Memfd;
    const fd: linux.fd_t = @intCast(created);
    if (linux.errno(linux.ftruncate(fd, @intCast(size))) != .SUCCESS) return error.Truncate;
    return fd;
}

// Snapshots on disk ------------------------------------------------------------------------------
//
// A directory of them, each `<name>.state` (DiskHeader, the snapshot's state, its checks' inputs,
// a bitmap of the pages it holds) and `<name>.mem` (those pages at their offsets: a sparse file).
// The first one saved holds all its pages; each later one only those that changed since its base
// (the one saved before it, named in its header), found by comparing each page's hash with the
// base's. Loading applies the chain, newest first, into a memfd: every page is read once, and
// the snapshot is then like any other (branches map it copy-on-write).

const page_size = std.heap.page_size_min;
const disk_magic: [8]u8 = "detsnap1".*;
pub const disk_name_max = 64;
/// A chain's length at most: deeper is a directory nobody pruned.
const disk_chain_max = 4096;

/// Where a run's snapshots of this build's layout go, under its snapshots directory: a chain
/// saved by another layout (a deploy changed it) is never reused, its moments saved again (an
/// analysis whose base snapshot was the previous build's had every future refuse it, srv3,
/// 2026-10-28).
pub fn layout_directory(arena: std.mem.Allocator, snapshots: []const u8) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s}/layout-{x:0>16}", .{ snapshots, layout_id });
}

/// This build's layout of a snapshot's state (a disk snapshot's, its directory's): its fields'
/// names, places and types, theirs in turn, hashed. Its size alone missed a field that fit in
/// padding (ingress_next, 2026-11-15): another build's snapshots loaded, the field undefined.
pub const layout_id: u64 = id: {
    @setEvalBranchQuota(10_000_000);
    var hasher = std.hash.Wyhash.init(0);
    layout_hash(Snapshot, &hasher);
    break :id hasher.final();
};

/// A type's layout into `hasher`: its name and size, and a struct's fields' names, offsets and
/// types in turn (an array's, an optional's or a union's what it holds); a pointer's by its name
/// alone (what it points to is not in the state).
fn layout_hash(comptime T: type, hasher: *std.hash.Wyhash) void {
    hasher.update(@typeName(T));
    hasher.update(std.mem.asBytes(&@as(u64, @sizeOf(T))));
    switch (@typeInfo(T)) {
        .@"struct" => |info| for (info.field_names, info.field_types) |name, field| {
            hasher.update(name);
            if (info.layout != .@"packed") hasher.update(std.mem.asBytes(&@as(u64, @offsetOf(T, name))));
            layout_hash(field, hasher);
        },
        .@"union" => |info| for (info.field_names, info.field_types) |name, field| {
            hasher.update(name);
            layout_hash(field, hasher);
        },
        .array => |info| layout_hash(info.child, hasher),
        .optional => |info| layout_hash(info.child, hasher),
        else => {},
    }
}

test layout_hash {
    // A field in the padding of two others: the same size, another layout.
    const Before = struct { a: u32, b: u64 };
    const After = struct { a: u32, c: u32, b: u64 };
    comptime std.debug.assert(@sizeOf(Before) == @sizeOf(After));
    const hash = struct {
        fn of(comptime T: type) u64 {
            var hasher = std.hash.Wyhash.init(0);
            layout_hash(T, &hasher);
            return hasher.final();
        }
    }.of;
    try std.testing.expect(comptime hash(Before) != hash(After));
    try std.testing.expectEqual(comptime hash(Before), comptime hash(Before));
}

const DiskHeader = extern struct {
    magic: [8]u8 = disk_magic,
    /// This build's layout of the state (layout_id): another build's snapshot is refused.
    layout: u64 = layout_id,
    memory_size: u64,
    check_used: u64,
    /// Saved at a hold point inside an idle skip (VM.Hold.Point): a replay of the timeline on
    /// from here goes on skipping.
    idle: u64,
    /// The snapshot whose pages this one's are changes from; empty: none, it holds them all.
    base: [disk_name_max]u8 = @splat(0),

    fn base_name(header: *const DiskHeader) []const u8 {
        return std.mem.sliceTo(&header.base, 0);
    }
};

/// The pages' hashes of the last snapshot saved (or of its base): shared with the children that
/// save, which update it (one at a time).
pub const PageHashes = struct {
    hashes: []u64,

    pub fn init(memory_size: u64) !PageHashes {
        const size = memory_size / page_size * @sizeOf(u64);
        const address = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{
            .TYPE = .SHARED,
            .ANONYMOUS = true,
        }, -1, 0);
        if (linux.errno(address) != .SUCCESS) return error.OutOfMemory;
        const hashes = @as([*]u64, @ptrFromInt(address))[0 .. memory_size / page_size];
        return .{ .hashes = hashes }; // Zeros: every page zero, as a fresh machine's.
    }

    pub fn deinit(page_hashes: *PageHashes) void {
        _ = linux.munmap(@ptrCast(page_hashes.hashes.ptr), page_hashes.hashes.len * @sizeOf(u64));
        page_hashes.* = undefined;
    }
};

/// A page's hash: 0 for a page of zeros (or one never touched), never 0 otherwise.
fn page_hash(bytes: *const [page_size]u8) u64 {
    if (std.mem.allEqual(u8, bytes, 0)) return 0;
    return std.hash.Wyhash.hash(0x6465746572, bytes) | 1;
}

/// Saves `snapshot` (its state captured, `memory` its machine's memory as of then) as
/// `<directory>/<name>`: the pages whose hash differs from `hashes` (all of them, against a
/// fresh table), which then become the base's for the next. `base` names the snapshot whose
/// pages `hashes` holds (null: none). Plain system calls: it runs in a forked child.
pub fn disk_save(
    snapshot: *const Snapshot,
    memory: []align(page_size) const u8,
    backing_fd: linux.fd_t,
    hashes: []u64,
    directory: []const u8,
    name: []const u8,
    base: ?[]const u8,
    idle: bool,
) !void {
    assert(memory.len == snapshot.memory_size);
    assert(hashes.len == memory.len / page_size);
    assert(name.len < disk_name_max);
    var path_buffer: [4096]u8 = undefined;
    // Written under a name of this process's, then renamed: two savers may write the same one
    // (the setup snapshot) at once, and a reader never sees half of one.
    const pid = linux.getpid();
    const memory_path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.mem.part{d}", .{ directory, name, pid }, 0);
    const memory_fd = try file_create(memory_path);
    defer _ = linux.close(memory_fd);
    if (linux.errno(linux.ftruncate(memory_fd, @intCast(memory.len))) != .SUCCESS) return error.Truncate;
    const bitmap = try std.heap.page_allocator.alloc(u64, @divCeil(hashes.len, 64));
    defer std.heap.page_allocator.free(bitmap);
    @memset(bitmap, 0);
    var candidates = try Candidates.init(memory, backing_fd);
    defer candidates.deinit();
    var offset: u64 = 0;
    while (offset < memory.len) : (offset += chunk_pages * page_size) {
        const size = @min(chunk_pages * page_size, memory.len - offset);
        const chunk = memory[offset..][0..size];
        // Changed pages, written in runs.
        var run_start: ?usize = null;
        for (0..size / page_size + 1) |index| {
            const changed = index < size / page_size and changed: {
                const at = offset / page_size + index;
                const bytes = chunk[index * page_size ..][0..page_size];
                const hash = if (!candidates.has(at)) 0 else page_hash(bytes);
                if (hash == hashes[at]) break :changed false;
                hashes[at] = hash;
                bitmap[at / 64] |= @as(u64, 1) << @intCast(at % 64);
                break :changed hash != 0; // A page now zero: in the bitmap, not the file.
            };
            if (changed) {
                if (run_start == null) run_start = index;
                continue;
            }
            const first = run_start orelse continue;
            run_start = null;
            const bytes = chunk[first * page_size .. index * page_size];
            try pwrite_all(memory_fd, bytes, offset + first * page_size);
        }
    }
    const state_path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.state.part{d}", .{ directory, name, pid }, 0);
    const state_fd = try file_create(state_path);
    defer _ = linux.close(state_fd);
    var header: DiskHeader = .{
        .memory_size = memory.len,
        .check_used = snapshot.events.check_used,
        .idle = @intFromBool(idle),
    };
    if (base) |text| {
        assert(text.len < disk_name_max);
        @memcpy(header.base[0..text.len], text);
    }
    var position: u64 = 0;
    for ([_][]const u8{
        std.mem.asBytes(&header),
        std.mem.asBytes(snapshot),
        snapshot.events.check_buffer[0..snapshot.events.check_used],
        std.mem.sliceAsBytes(bitmap),
    }) |part| {
        try pwrite_all(state_fd, part, position);
        position += part.len;
    }
    // The memory first: a state names a complete snapshot.
    for ([_][]const u8{ "mem", "state" }) |kind| {
        var from_buffer: [4096]u8 = undefined;
        const from = try std.fmt.bufPrintSentinel(&from_buffer, "{s}/{s}.{s}.part{d}", .{ directory, name, kind, pid }, 0);
        const to = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.{s}", .{ directory, name, kind }, 0);
        if (linux.errno(linux.rename(from, to)) != .SUCCESS) return error.Rename;
    }
}

/// `<directory>/<name>.hashes`: its pages' hashes (`hashes` once disk_save wrote it: the whole
/// snapshot's), so that a snapshot made later from it (a timeline's node loaded from it) saves
/// against it, the pages that changed alone. Plain system calls: it runs in a forked child.
pub fn disk_hashes_save(hashes: []const u64, directory: []const u8, name: []const u8) !void {
    var path_buffer: [4096]u8 = undefined;
    const pid = linux.getpid();
    const part = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.hashes.part{d}", .{ directory, name, pid }, 0);
    const fd = try file_create(part);
    defer _ = linux.close(fd);
    try pwrite_all(fd, std.mem.sliceAsBytes(hashes), 0);
    var final_buffer: [4096]u8 = undefined;
    const final = try std.fmt.bufPrintSentinel(&final_buffer, "{s}/{s}.hashes", .{ directory, name }, 0);
    if (linux.errno(linux.rename(part, final)) != .SUCCESS) return error.Rename;
}

/// Whether `<directory>/<name>.hashes` is there: renamed in after the snapshot's own files, it
/// says a write ended (holders.Owner.leave_to_disk's).
pub fn disk_hashes_exist(directory: []const u8, name: []const u8) bool {
    var path_buffer: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.hashes", .{ directory, name }, 0) catch return false;
    return linux.errno(linux.access(path, std.posix.F_OK)) == .SUCCESS;
}

/// Reads `<directory>/<name>.hashes` into `hashes` (its pages' count exactly).
pub fn disk_hashes_load(hashes: []u64, directory: []const u8, name: []const u8) !void {
    var path_buffer: [4096]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.hashes", .{ directory, name }, 0);
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return error.HashesMissing;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    // Exactly its size: another machine's are refused.
    const size = linux.lseek(fd, 0, linux.SEEK.END);
    if (linux.errno(size) != .SUCCESS or size != hashes.len * @sizeOf(u64)) return error.HashesDiffer;
    try pread_all(fd, std.mem.sliceAsBytes(hashes), 0);
}

/// How many snapshots `<directory>/<name>` takes to load (it and its bases), from their headers.
pub fn disk_chain_depth(directory: []const u8, name: []const u8) !u32 {
    var current_buffer: [disk_name_max]u8 = undefined;
    @memcpy(current_buffer[0..name.len], name);
    var current: []const u8 = current_buffer[0..name.len];
    var depth: u32 = 1;
    while (depth <= disk_chain_max) : (depth += 1) {
        var path_buffer: [4096]u8 = undefined;
        const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.state", .{ directory, current }, 0);
        const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(opened) != .SUCCESS) return error.SnapshotMissing;
        const fd: linux.fd_t = @intCast(opened);
        defer _ = linux.close(fd);
        var header: DiskHeader = undefined;
        try pread_all(fd, std.mem.asBytes(&header), 0);
        if (!std.mem.eql(u8, &header.magic, &disk_magic)) return error.NotASnapshot;
        const base = header.base_name();
        if (base.len == 0) return depth;
        @memcpy(current_buffer[0..base.len], base);
        current = current_buffer[0..base.len];
    }
    return error.SnapshotChainTooLong;
}

/// Whether `<directory>/<name>` was saved at a hold point inside an idle skip (its header): a
/// replay on from it goes on skipping (VM.Options.from_hold).
pub fn disk_idle(directory: []const u8, name: []const u8) !bool {
    const header = try disk_header(directory, name);
    return header.idle != 0;
}

/// A snapshot's header alone on disk, naming its base: for tests of what reads a holder's base
/// (holders.zig's kept ones), which need no state or memory behind it.
pub fn disk_header_write(directory: []const u8, name: []const u8, base: ?[]const u8) !void {
    var header: DiskHeader = .{ .memory_size = 0, .check_used = 0, .idle = 0 };
    if (base) |known| {
        assert(known.len < disk_name_max);
        @memcpy(header.base[0..known.len], known);
    }
    var path_buffer: [4096]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.state", .{ directory, name }, 0);
    const opened = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644);
    if (linux.errno(opened) != .SUCCESS) return error.SnapshotNotWritten;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    try pwrite_all(fd, std.mem.asBytes(&header), 0);
}

/// The snapshot `<directory>/<name>`'s pages are changes from (into `buffer`): empty for none.
pub fn disk_base(directory: []const u8, name: []const u8, buffer: *[disk_name_max]u8) ![]const u8 {
    const header = try disk_header(directory, name);
    const base = header.base_name();
    @memcpy(buffer[0..base.len], base);
    return buffer[0..base.len];
}

fn disk_header(directory: []const u8, name: []const u8) !DiskHeader {
    var path_buffer: [4096]u8 = undefined;
    const path = try std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.state", .{ directory, name }, 0);
    const opened = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(opened) != .SUCCESS) return error.SnapshotMissing;
    const fd: linux.fd_t = @intCast(opened);
    defer _ = linux.close(fd);
    var header: DiskHeader = undefined;
    try pread_all(fd, std.mem.asBytes(&header), 0);
    if (!std.mem.eql(u8, &header.magic, &disk_magic)) return error.NotASnapshot;
    return header;
}

/// The hashes of `memory`'s pages, into `hashes` (what disk_save compares with).
pub fn pages_hash(memory: []align(page_size) const u8, backing_fd: linux.fd_t, hashes: []u64) !void {
    assert(hashes.len == memory.len / page_size);
    var candidates = try Candidates.init(memory, backing_fd);
    defer candidates.deinit();
    for (hashes, 0..) |*hash, index| {
        const bytes = memory[index * page_size ..][0..page_size];
        hash.* = if (candidates.has(index)) page_hash(bytes) else 0;
    }
}

/// Whether `<directory>/<name>` was saved.
pub fn disk_exists(directory: []const u8, name: []const u8) bool {
    var path_buffer: [4096]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/{s}.state", .{ directory, name }, 0) catch
        return false;
    return linux.errno(linux.access(path, std.posix.F_OK)) == .SUCCESS;
}

/// A tree's root among the snapshots on disk: its name there (the setup's, every chain's first
/// base) and its memory (Snapshot.root's memfd).
pub const DiskRoot = struct { name: []const u8, fd: linux.fd_t };

fn disk_chain_reaches(directory: []const u8, name: []const u8, target: []const u8) bool {
    var current_buffer: [disk_name_max]u8 = undefined;
    if (name.len > disk_name_max) return false;
    @memcpy(current_buffer[0..name.len], name);
    var current: []const u8 = current_buffer[0..name.len];
    var depth: u32 = 0;
    while (depth < disk_chain_max) : (depth += 1) {
        if (depth > 0 and std.mem.eql(u8, current, target)) return true;
        const header = disk_header(directory, current) catch return false;
        const base = header.base_name();
        if (base.len == 0) return false;
        @memcpy(current_buffer[0..base.len], base);
        current = current_buffer[0..base.len];
    }
    return false;
}

/// Loads `<directory>/<name>` and the chain of bases it needs: its memory into a memfd of its
/// own, its checks' inputs into `check_buffer`. With `root`, a chain that reaches it stops there:
/// the memfd holds only the pages above it (zeros written: a hole is the root's page), base_fd
/// the root's, as a node over the root made in memory (ParadeDB's run 2098: a node loaded from
/// a holder on disk held 20.08 GiB beside those over the root of 0.36 to 0.59).
pub fn disk_load(
    snapshot: *Snapshot,
    arena: std.mem.Allocator,
    io: std.Io,
    directory: []const u8,
    name: []const u8,
    check_buffer: []u8,
    root: ?DiskRoot,
) !void {
    const cwd = std.Io.Dir.cwd();
    const packed_overlay = macos_overlay and root != null and
        disk_chain_reaches(directory, name, root.?.name);
    var packed_count: u64 = 0;
    var memory_fd: ?linux.fd_t = null;
    errdefer if (memory_fd) |fd| {
        _ = linux.close(fd);
    };
    var loaded: []u64 = &.{}; // The pages already taken from a newer one.
    var current: []const u8 = name;
    var depth: u32 = 0;
    var over_root: linux.fd_t = -1;
    while (true) : (depth += 1) {
        if (depth == disk_chain_max) return error.SnapshotChainTooLong;
        if (root) |known| if (depth > 0 and std.mem.eql(u8, current, known.name)) {
            over_root = known.fd; // The rest is the root's memory.
            break;
        };
        const state_path = try std.fmt.allocPrint(arena, "{s}/{s}.state", .{ directory, current });
        const state = try cwd.readFileAlloc(io, state_path, arena, .unlimited);
        if (state.len < @sizeOf(DiskHeader)) return error.SnapshotTruncated;
        var header: DiskHeader = undefined;
        @memcpy(std.mem.asBytes(&header), state[0..@sizeOf(DiskHeader)]);
        if (!std.mem.eql(u8, &header.magic, &disk_magic)) return error.NotASnapshot;
        if (header.layout != layout_id) return error.SnapshotOfAnotherBuild;
        const pages = header.memory_size / page_size;
        const words = @divCeil(pages, 64);
        const state_end = @sizeOf(DiskHeader) + @sizeOf(Snapshot) + header.check_used;
        if (state.len != state_end + words * @sizeOf(u64)) return error.SnapshotTruncated;
        if (depth == 0) {
            @memcpy(std.mem.asBytes(snapshot), state[@sizeOf(DiskHeader)..][0..@sizeOf(Snapshot)]);
            snapshot.base_fd = -1;
            snapshot.root = false;
            if (header.check_used > check_buffer.len) return error.SnapshotChecksTooLarge;
            @memcpy(check_buffer[0..header.check_used], state[@sizeOf(DiskHeader) + @sizeOf(Snapshot) ..][0..header.check_used]);
            if (snapshot.memory_size != header.memory_size) return error.SnapshotTruncated;
            memory_fd = if (packed_overlay) try overlay_create() else try memfd(header.memory_size);
            loaded = try arena.alloc(u64, words);
            @memset(loaded, 0);
        } else if (header.memory_size != snapshot.memory_size) return error.SnapshotChainDiffers;
        const bitmap = try arena.alloc(u64, words);
        @memcpy(std.mem.sliceAsBytes(bitmap), state[state_end..]);
        const memory_path = try std.fmt.allocPrintSentinel(arena, "{s}/{s}.mem", .{ directory, current }, 0);
        const opened = linux.open(memory_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
        if (linux.errno(opened) != .SUCCESS) return error.SnapshotMemoryMissing;
        const source: linux.fd_t = @intCast(opened);
        defer _ = linux.close(source);
        if (packed_overlay) {
            try pages_apply_packed(source, memory_fd.?, bitmap, loaded, &packed_count);
        } else {
            try pages_apply(source, memory_fd.?, bitmap, loaded, root != null);
        }
        const base = header.base_name();
        if (base.len == 0) break;
        current = try arena.dupe(u8, base);
    }
    if (packed_overlay) try overlay_finish(memory_fd.?, packed_count);
    snapshot.memory_fd = memory_fd.?;
    snapshot.base_fd = over_root;
}

fn pages_apply_packed(
    source: linux.fd_t,
    target: linux.fd_t,
    bitmap: []const u64,
    loaded: []u64,
    written_count: *u64,
) !void {
    const run_pages_max = 64;
    const buffer = try std.heap.page_allocator.alloc(u8, run_pages_max * page_size);
    defer std.heap.page_allocator.free(buffer);
    const out_batch = try std.heap.page_allocator.alloc(OverlayEntry, run_pages_max);
    defer std.heap.page_allocator.free(out_batch);
    var page: usize = 0;
    const pages = bitmap.len * 64;
    while (page < pages) {
        const word = bitmap[page / 64] & ~loaded[page / 64];
        if (word >> @intCast(page % 64) == 0) {
            page = (page / 64 + 1) * 64;
            continue;
        }
        if (word & (@as(u64, 1) << @intCast(page % 64)) == 0) {
            page += 1;
            continue;
        }
        var end = page;
        while (end < pages and end - page < run_pages_max) : (end += 1) {
            const bit = @as(u64, 1) << @intCast(end % 64);
            if (bitmap[end / 64] & bit == 0 or loaded[end / 64] & bit != 0) break;
            loaded[end / 64] |= bit;
        }
        const count = end - page;
        const bytes = buffer[0 .. count * page_size];
        try pread_all(source, bytes, page * page_size);
        for (0..count) |i| {
            out_batch[i] = .{
                .page_index = page + i,
                .data = bytes[i * page_size ..][0..page_size].*,
            };
        }
        const off = @sizeOf(OverlayHeader) + written_count.* * @sizeOf(OverlayEntry);
        try pwrite_all(target, std.mem.sliceAsBytes(out_batch[0..count]), off);
        written_count.* += count;
        page = end;
    }
}

/// The pages of `bitmap` not in `loaded` yet: copied from `source` (zeros skipped: a memfd reads
/// as zeros), and then in `loaded`.
/// `zeros`: written too (over a root, a page of zeros is not the root's page a hole would be).
fn pages_apply(source: linux.fd_t, target: linux.fd_t, bitmap: []const u64, loaded: []u64, zeros: bool) !void {
    const run_pages_max = 256;
    var buffer: [run_pages_max * page_size]u8 align(page_size) = undefined;
    var page: usize = 0;
    const pages = bitmap.len * 64;
    while (page < pages) {
        const word = bitmap[page / 64] & ~loaded[page / 64];
        if (word >> @intCast(page % 64) == 0) {
            page = (page / 64 + 1) * 64;
            continue;
        }
        if (word & (@as(u64, 1) << @intCast(page % 64)) == 0) {
            page += 1;
            continue;
        }
        // A run of pages to take, at most a buffer of them.
        var end = page;
        while (end < pages and end - page < run_pages_max) : (end += 1) {
            const bit = @as(u64, 1) << @intCast(end % 64);
            if (bitmap[end / 64] & bit == 0 or loaded[end / 64] & bit != 0) break;
            loaded[end / 64] |= bit;
        }
        const bytes = buffer[0 .. (end - page) * page_size];
        try pread_all(source, bytes, page * page_size);
        if (zeros) {
            try pwrite_all(target, bytes, page * page_size);
            page = end;
            continue;
        }
        var index: usize = 0;
        while (index < end - page) {
            if (std.mem.allEqual(u8, bytes[index * page_size ..][0..page_size], 0)) {
                index += 1;
                continue;
            }
            var last = index + 1;
            while (last < end - page and !std.mem.allEqual(u8, bytes[last * page_size ..][0..page_size], 0)) last += 1;
            try pwrite_all(target, bytes[index * page_size .. last * page_size], (page + index) * page_size);
            index = last;
        }
        page = end;
    }
}

fn file_create(path: [:0]const u8) !linux.fd_t {
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const opened = linux.open(path, flags, 0o644);
    if (linux.errno(opened) != .SUCCESS) return error.SnapshotCreate;
    return @intCast(opened);
}

fn pwrite_all(fd: linux.fd_t, bytes: []const u8, offset: u64) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const written = linux.pwrite(fd, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
        if (linux.errno(written) != .SUCCESS or written == 0) return error.Write;
        done += written;
    }
}

fn pread_all(fd: linux.fd_t, bytes: []u8, offset: u64) !void {
    var done: usize = 0;
    while (done < bytes.len) {
        const read = linux.pread(fd, bytes[done..].ptr, bytes.len - done, @intCast(offset + done));
        if (linux.errno(read) != .SUCCESS) return error.Read;
        if (read == 0) return error.SnapshotTruncated;
        done += read;
    }
}

/// Loads everything but memory into a freshly created vCPU and VM.
pub fn restore(snapshot: *const Snapshot, vm: *VM) !void {
    assert(vm.deterministic or vm.fast); // A fast VM going on from one (init_fast_from_snapshot).
    assert(vm.memory.len == snapshot.memory_size);
    if (hvf.enabled) {
        try vm.hvfRestoreState(&snapshot.hvf_state);
    } else {
        const fd = vm.vcpu_fd;
        _ = try kvm.ioctl(fd, kvm.SET_SREGS, @intFromPtr(&snapshot.sregs));
        _ = try kvm.ioctl(fd, kvm.SET_REGS, @intFromPtr(&snapshot.regs));
        _ = try kvm.ioctl(fd, kvm.SET_XCRS, @intFromPtr(&snapshot.xcrs));
        _ = try kvm.ioctl(fd, kvm.SET_XSAVE, @intFromPtr(&snapshot.xsave));
        try restore_msrs(snapshot, fd);
        _ = try kvm.ioctl(fd, kvm.SET_LAPIC, @intFromPtr(&snapshot.lapic));
        _ = try kvm.ioctl(fd, kvm.SET_VCPU_EVENTS, @intFromPtr(&snapshot.vcpu_events));
        _ = try kvm.ioctl(fd, kvm.SET_MP_STATE, @intFromPtr(&snapshot.mp_state));
        _ = try kvm.ioctl(fd, kvm.SET_DEBUGREGS, @intFromPtr(&snapshot.debugregs));
        for (&snapshot.irqchips) |*chip| {
            _ = try kvm.ioctl(vm.vm_fd, kvm.SET_IRQCHIP, @intFromPtr(chip));
        }
    }
    // What only means something in the process that made the snapshot (`local_count`) stays
    // this machine's: its buffers and file descriptors. A snapshot from disk was made by another.
    const output_fd = vm.serial.output_fd;
    vm.serial = snapshot.serial;
    vm.serial.output_fd = output_fd;
    vm.rtc = snapshot.rtc;
    vm.pit = snapshot.pit;
    // Disk contents never change; the devices' ring positions and registers do.
    if (vm.block_count != snapshot.block_count) return error.SnapshotDisksDiffer;
    var disk_fds: [vm.blocks.len]linux.fd_t = undefined;
    for (vm.blocks[0..vm.block_count], disk_fds[0..vm.block_count]) |block, *disk_fd| {
        disk_fd.* = block.fd;
    }
    vm.blocks = snapshot.blocks;
    for (vm.blocks[0..vm.block_count], disk_fds[0..vm.block_count]) |*block, disk_fd| {
        block.fd = disk_fd;
    }
    const parse_buffer = vm.events.parse_buffer;
    const check_buffer = vm.events.check_buffer;
    vm.events = snapshot.events;
    vm.events.parse_buffer = parse_buffer;
    vm.events.check_buffer = check_buffer;
    if (vm.events.check_used > check_buffer.len) return error.SnapshotChecksTooLarge;
    vm.ingress_next = snapshot.ingress_next;
    vm.branches_offset = snapshot.branches;
    assert(vm.target_branches == 0);
}

// Pointers in a snapshot's state: Events' parse and check buffers and retroactive patterns,
// which `restore` takes from the machine instead (and the checks' inputs travel apart, on
// disk). A new one must be handled there before this count changes.
comptime {
    @setEvalBranchQuota(100_000);
    if (pointer_count(Snapshot) != 3) @compileError("a snapshot's state has a new pointer: " ++
        "make restore keep the machine's own (and disk_save carry what it points to)");
}

fn pointer_count(comptime T: type) comptime_int {
    return switch (@typeInfo(T)) {
        .pointer => 1,
        .optional => |info| pointer_count(info.child),
        .array => |info| pointer_count(info.child),
        .@"struct" => |info| count: {
            var count = 0;
            for (info.field_types) |field| count += pointer_count(field);
            break :count count;
        },
        .@"union" => |info| count: {
            var count = 0;
            for (info.field_types) |field| count += pointer_count(field);
            break :count count;
        },
        else => 0,
    };
}

/// An exit that needs completion (port I/O) is completed by the next KVM_RUN. KVM's protocol for
/// saving state at such a point: run with immediate_exit set, which completes it and returns.
fn complete_pending_io(vm: *VM) !void {
    if (hvf.enabled) return;
    vm.run.immediate_exit = 1;
    defer vm.run.immediate_exit = 0;
    vm.state_cached = null;
    const result = kvm.ioctl(vm.vcpu_fd, kvm.RUN, 0);
    if (result) |_| return error.ImmediateExitIgnored else |err| switch (err) {
        error.Interrupted => {},
        else => return err,
    }
}

fn save_vcpu(snapshot: *Snapshot, fd: linux.fd_t) !void {
    assert(fd >= 0);
    _ = try kvm.ioctl(fd, kvm.GET_REGS, @intFromPtr(&snapshot.regs));
    _ = try kvm.ioctl(fd, kvm.GET_SREGS, @intFromPtr(&snapshot.sregs));
    _ = try kvm.ioctl(fd, kvm.GET_XSAVE, @intFromPtr(&snapshot.xsave));
    _ = try kvm.ioctl(fd, kvm.GET_XCRS, @intFromPtr(&snapshot.xcrs));
    _ = try kvm.ioctl(fd, kvm.GET_LAPIC, @intFromPtr(&snapshot.lapic));
    _ = try kvm.ioctl(fd, kvm.GET_VCPU_EVENTS, @intFromPtr(&snapshot.vcpu_events));
    _ = try kvm.ioctl(fd, kvm.GET_MP_STATE, @intFromPtr(&snapshot.mp_state));
    _ = try kvm.ioctl(fd, kvm.GET_DEBUGREGS, @intFromPtr(&snapshot.debugregs));
    assert(snapshot.regs.rip != 0);
}

/// Every MSR KVM can save, read one at a time: KVM_GET_MSRS stops at the first failure.
fn save_msrs(snapshot: *Snapshot, vm: *VM) !void {
    var list: kvm.MsrList(msr_count_max) = .{ .count = msr_count_max, .indices = undefined };
    _ = try kvm.ioctl(vm.kvm_fd, kvm.GET_MSR_INDEX_LIST, @intFromPtr(&list));
    assert(list.count <= msr_count_max);
    snapshot.msrs.count = 0;
    for (list.indices[0..list.count]) |index| {
        var one: kvm.Msrs(1) = .{ .count = 1, .entries = .{.{ .index = index, .data = 0 }} };
        const read = try kvm.ioctl(vm.vcpu_fd, kvm.GET_MSRS, @intFromPtr(&one));
        if (read != 1) continue; // Not readable for this vCPU's CPUID: nothing to restore.
        snapshot.msrs.entries[snapshot.msrs.count] = one.entries[0];
        snapshot.msrs.count += 1;
    }
    assert(snapshot.msrs.count <= list.count);
}

fn restore_msrs(snapshot: *const Snapshot, fd: linux.fd_t) !void {
    assert(snapshot.msrs.count <= msr_count_max);
    for (snapshot.msrs.entries[0..snapshot.msrs.count]) |entry| {
        var one: kvm.Msrs(1) = .{ .count = 1, .entries = .{entry} };
        const written = try kvm.ioctl(fd, kvm.SET_MSRS, @intFromPtr(&one));
        if (written != 1) std.log.debug("MSR 0x{x} not restorable", .{entry.index});
    }
}

test "a chain on disk that reaches the root loads over it: only the pages above it, zeros written" {
    var path_buffer: [64]u8 = undefined;
    const directory_z = try std.fmt.bufPrintSentinel(&path_buffer, "/tmp/determinismo-disk-root-test-{d}", .{linux.getpid()}, 0);
    const directory: []const u8 = directory_z;
    _ = linux.mkdir(directory_z, 0o755);
    defer {
        for ([_][]const u8{ "root.state", "root.mem", "h1-10.state", "h1-10.mem" }) |name| {
            var file_buffer: [128]u8 = undefined;
            const file = std.fmt.bufPrintSentinel(&file_buffer, "{s}/{s}", .{ directory, name }, 0) catch continue;
            _ = linux.unlink(file);
        }
        _ = linux.rmdir(directory_z);
    }
    const pages = 64;
    const size = pages * page_size;
    // The root: pages 0..31 written (each its own byte).
    const root = try memfd(size);
    defer _ = linux.close(root);
    var fill: [page_size]u8 = undefined;
    for (0..32) |index| {
        @memset(&fill, @intCast(index + 1));
        try pwrite_all(root, &fill, index * page_size);
    }
    const map = struct {
        fn of(fd: linux.fd_t, kind: linux.MAP_TYPE) ![]align(page_size) u8 {
            const address = linux.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = kind }, fd, 0);
            if (linux.errno(address) != .SUCCESS) return error.Map;
            return @as([*]align(page_size) u8, @ptrFromInt(address))[0..size];
        }
    };
    var state: Snapshot = undefined;
    @memset(std.mem.asBytes(&state), 0);
    state.memory_fd = -1;
    state.base_fd = -1;
    state.memory_size = size;
    const root_memory = try map.of(root, .SHARED);
    defer _ = linux.munmap(root_memory.ptr, root_memory.len);
    // As the setup's origin is written (holders' setup_origin_write): a table of zeros, which the
    // save fills with the root's pages' hashes, every page that holds data written.
    var hashes: [pages]u64 = @splat(0);
    try disk_save(&state, root_memory, root, &hashes, directory, "root", null, false);
    // A branch of it: three pages changed (one to zeros), saved against it.
    const branch = try map.of(root, .PRIVATE);
    defer _ = linux.munmap(branch.ptr, branch.len);
    branch[3 * page_size + 7] = 0xaa;
    @memset(branch[5 * page_size ..][0..page_size], 0);
    branch[40 * page_size + 1] = 0xbb;
    try disk_save(&state, branch, root, &hashes, directory, "h1-10", "root", false);
    var arena_state: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const whole = try arena.alloc(u8, size);
    for ([_]?DiskRoot{ .{ .name = "root", .fd = root }, null }) |given| {
        var loaded: Snapshot = undefined;
        try loaded.disk_load(arena, std.testing.io, directory, "h1-10", &.{}, given);
        defer _ = linux.close(loaded.memory_fd);
        var stat: linux.Statx = undefined;
        try std.testing.expect(linux.errno(linux.statx(loaded.memory_fd, "", linux.AT.EMPTY_PATH, .{ .BLOCKS = true }, &stat)) == .SUCCESS);
        if (given != null) {
            // Over the root: its three pages alone, the zeros among them (+ metadata block on macOS).
            try std.testing.expectEqual(root, loaded.base_fd);
            if (macos_overlay) {
                try std.testing.expect(stat.blocks * 512 >= 3 * page_size and stat.blocks * 512 <= 4 * page_size);
            } else {
                try std.testing.expectEqual(@as(u64, 3 * page_size), stat.blocks * 512);
            }
        } else {
            try std.testing.expectEqual(@as(linux.fd_t, -1), loaded.base_fd);
            try std.testing.expect(stat.blocks * 512 > 3 * page_size);
        }
        try loaded.memory_read(whole, 0);
        try std.testing.expectEqualSlices(u8, branch, whole);
    }
}

test "a snapshot's page hashes round-trip, and its chain's depth is read from the headers" {
    var path_buffer: [64]u8 = undefined;
    const directory_z = try std.fmt.bufPrintSentinel(&path_buffer, "/tmp/determinismo-snapshot-test-{d}", .{linux.getpid()}, 0);
    const directory: []const u8 = directory_z;
    _ = linux.mkdir(directory_z, 0o755);
    defer _ = linux.rmdir(directory_z);
    const hashes = [_]u64{ 0, 7, 9, 0 };
    try disk_hashes_save(&hashes, directory, "h1-5");
    var read: [4]u64 = undefined;
    try disk_hashes_load(&read, directory, "h1-5");
    try std.testing.expectEqualSlices(u64, &hashes, &read);
    var longer: [5]u64 = undefined; // Another machine's size: refused.
    try std.testing.expectError(error.HashesDiffer, disk_hashes_load(&longer, directory, "h1-5"));
    // h3-9 on h2-7 on h1-5 (headers alone: what the depth reads).
    for ([_][2][]const u8{ .{ "h1-5", "" }, .{ "h2-7", "h1-5" }, .{ "h3-9", "h2-7" } }) |entry| {
        var header: DiskHeader = .{ .memory_size = 4 * page_size, .check_used = 0, .idle = 0 };
        @memcpy(header.base[0..entry[1].len], entry[1]);
        var file_buffer: [128]u8 = undefined;
        const file = try std.fmt.bufPrintSentinel(&file_buffer, "{s}/{s}.state", .{ directory, entry[0] }, 0);
        const fd = try file_create(file);
        defer _ = linux.close(fd);
        try pwrite_all(fd, std.mem.asBytes(&header), 0);
    }
    try std.testing.expectEqual(@as(u32, 3), try disk_chain_depth(directory, "h3-9"));
    try std.testing.expectEqual(@as(u32, 1), try disk_chain_depth(directory, "h1-5"));
    try std.testing.expectError(error.SnapshotMissing, disk_chain_depth(directory, "h9-1"));
    for ([_][]const u8{ "h1-5.hashes", "h1-5.state", "h2-7.state", "h3-9.state" }) |name| {
        var file_buffer: [128]u8 = undefined;
        const file = try std.fmt.bufPrintSentinel(&file_buffer, "{s}/{s}", .{ directory, name }, 0);
        _ = linux.unlink(file);
    }
}
