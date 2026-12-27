// SPDX-License-Identifier: MIT
//! det-agent: runs commands the platform pushes into the guest at a chosen moment (multiverse
//! debugging: "at this moment, run this"). It sleeps in the guest module until the platform
//! raises its interrupt, so timelines that push nothing never see it run.
//!
//! For each action (a shell command line) it emits `exec_start`, the command's output as
//! `exec_output` events, and `exec_done` with the exit status, each with the action's `id` (its
//! number). `det:background <command>` runs the command beside the next ones (Antithesis's
//! run_in_background): its exec_start says `"background":true` as soon as it is started (the
//! platform goes on to the next step then), its output and exec_done follow as it runs.
const std = @import("std");
const assert = std.debug.assert;
const linux = std.os.linux;
const sdk = @import("determinismo");
const faults = @import("faults.zig");
const nodes = @import("nodes.zig");

/// The platform's action where a timeline begins at a moment of another (VM.Options
/// .branch_signal): not a command, no events; the fault injector hears of it (faults.zig).
const branch_action = "det:branch";
const background_action = "det:background ";
/// A moment's script with steps of the platform's (a wait, a background command) holds the
/// timeline from its end (det-init waits for hold_path, as for busy_path) until it releases it.
/// `det:explore-here`: the fast VM explored from here (docs/DEVELOPING.md). Its other CPUs go
/// offline, the platform saves the machine (sdk.explore_here), and then: in the fast VM, the
/// CPUs come back; in a timeline started from it, the dev mode's composer starts the timeline.
const explore_here_action = "det:explore-here";
const hold_action = "det:hold";
const release_action = "det:release";
/// A fresh future from the moment (VM.Options.fresh_seed): the kernel's generator reseeded from
/// a platform decision (now drawn from the new seed), so what processes draw afresh differs from
/// the timeline's too, and the fault injector perturbs at once, as at a tree's branch point.
/// Written as a shell no-op (`:`): an agent older than it runs it, harmlessly.
const reseed_action = ": det:reseed";
/// `det:send <path> <base64>`: the bytes written to a file or FIFO there, no command run (a
/// session's REPL: each message to the relay's FIFO, det-nrepl-relay serve, without a process
/// started for it). Not a command: no events but its end.
const send_action = "det:send ";
/// Raw binary hot-swap protocol for `--program-follow`:
///   `det:put\x00B`           begin streaming a new test program into /run/det/program.part
///   `det:put\x00D<raw>`      append up to 4071 raw bytes (no base64, no fork/exec)
///   `det:put\x00E`           close, atomically rename to /run/det/program (0755), emit program_swapped
///   `det:go`                 release composer's post-setup `/run/det-program-go` FIFO
const put_prefix = "det:put\x00";
const go_action = "det:go";
const program_override_dir = "/run/det";
const program_override_part = "/run/det/program.part";
const program_override_path = "/run/det/program";
pub const commands_override_path = "/run/det/commands.json";
const commands_override_part = "/run/det/commands.json.part";
const program_go_path = "/run/det-program-go";
pub const hold_path = "/run/det-agent-hold";
/// `det:frozen <command>`: the command run with the rest of the guest held still (frozen_run),
/// so that what it reads is the moment's, not a moment its own run let the system reach (a
/// paused probe's long read went on past a node's crash: local-fs run 742, timeline 261).
const frozen_action = "det:frozen ";
/// Where frozen_run holds the root cgroup's processes for a step: a cgroup of its own only
/// then, since the cpu controller root gives its children would otherwise make the runner's side
/// one group against the nodes, where each of its processes is one task beside them.
const held_cgroup = "/sys/fs/cgroup/det-held";
const nodes_cgroup = "/sys/fs/cgroup/nodes";
const root_procs = "/sys/fs/cgroup/cgroup.procs";
/// `det:scenario-pause`: the scenario's own processes (the runner, the composer and its drivers,
/// the fault injector, the test program, all they started) frozen, the nodes and what serves them
/// (the sinks draining their output, det-nodes) left running: a person's session at a moment, the
/// system answering only them (a REPL inside the guest beside the workload's clients and faults
/// competed with both). `det:scenario-resume` undoes it. A cgroup of its own: det:frozen's thaws
/// what it froze, never these.
const scenario_pause_action = "det:scenario-pause";
const scenario_resume_action = "det:scenario-resume";
const scenario_cgroup = "/sys/fs/cgroup/det-scenario-paused";
/// The scenario's processes by name (/proc/<pid>/comm), and whatever descends from them.
const scenario_comms = [_][]const u8{ "det-runner", "det-composer", "det-faults", "program" };
/// The kernel's thread maker: every kernel thread is its child (pid 1 is det-init).
const kthreadd: linux.pid_t = 2;

/// det:send's: "<path> <base64>" decoded and written there with one write; its status.
/// The CPUs past the first, offline (or online again): Linux's CPU hotplug, by sysfs.
fn cpus_online(online: bool) u32 {
    var changed: u32 = 0;
    var path_buffer: [64]u8 = undefined;
    for (1..cpus_max) |cpu| {
        const path = std.fmt.bufPrintSentinel(&path_buffer, "/sys/devices/system/cpu/cpu{d}/online", .{cpu}, 0) catch unreachable;
        const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
        if (linux.errno(fd) != .SUCCESS) continue; // Absent: past the machine's CPUs.
        defer _ = linux.close(@intCast(fd));
        const text = if (online) "1" else "0";
        if (linux.errno(linux.write(@intCast(fd), text.ptr, 1)) == .SUCCESS) changed += 1;
    }
    return changed;
}

const cpus_max = 32; // The fast VM's most (src/mptable.zig).

/// CPU 0 off its LAPIC timer (KVM's, on host time) and onto the PIT, the timer a deterministic
/// machine drives: Linux takes the next device it has when one is unbound. Once is enough: CPU
/// 0 keeps the PIT after (a later explore-here finds no lapic to unbind).
fn cpu0_on_pit() bool {
    // Its device now ("lapic", or "lapic-deadline" with TSC-deadline mode).
    var name_buffer: [64]u8 = undefined;
    const current = linux.open("/sys/devices/system/clockevents/clockevent0/current_device", .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(current) != .SUCCESS) return false;
    const size = linux.read(@intCast(current), &name_buffer, name_buffer.len);
    _ = linux.close(@intCast(current));
    if (linux.errno(size) != .SUCCESS) return false;
    const name = std.mem.trim(u8, name_buffer[0..size], " \n");
    if (!std.mem.startsWith(u8, name, "lapic")) return false; // On the PIT already.
    const unbind = linux.open("/sys/devices/system/clockevents/clockevent0/unbind_device", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(unbind) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(unbind));
    return linux.errno(linux.write(@intCast(unbind), name.ptr, name.len)) == .SUCCESS;
}

/// Null when it said itself done already (a held machine's, before saying it is held).
fn explore_here() ?u8 {
    const offline = cpus_online(false);
    const moved = cpu0_on_pit();
    sdk.event("explore_here_ready", .{ .offline = offline, .pit = moved });
    const where = sdk.explore_here();
    if (where == .held) {
        // A held machine: its own commands come as actions, the scenario never starts. Its
        // kernel's randomness reseeded here, as the composer's timelines part does (a decision:
        // each timeline its own, every replay the same): else every timeline from the snapshot
        // drew the same bytes, and a CI shard's flaky test agreed in all of them.
        kernel_reseed();
        // Done, then held: the platform's command for it (explore --exec-at-start, at this event)
        // comes after this step's end, never taken for it.
        done(0, 0, false);
        sdk.event("explore_here_held", .{ .offline = offline });
        return null;
    }
    if (where == .timeline) {
        // Its settings first (the platform's next action, sent with the answer): the composer
        // and the fault injector read them, not the fast VM's command line.
        timeline_cmdline_take();
        // A timeline: the dev mode's composer, waiting, starts it.
        const fd = linux.open(sdk.dev_go_path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .CLOEXEC = true }, 0);
        if (linux.errno(fd) != .SUCCESS) return 1;
        defer _ = linux.close(@intCast(fd));
        _ = linux.write(@intCast(fd), "go\n", 3);
        return 0;
    }
    const online = cpus_online(true);
    sdk.event("explore_here_done", .{ .offline = offline, .online = online });
    return 0;
}

/// The timeline's command line, the platform's action `det:cmdline <line>` given with the
/// explore-here answer, written to sdk.timeline_cmdline_path (none given: nothing written, the
/// kernel's stays).
fn timeline_cmdline_take() void {
    const device = linux.open(sdk.device_path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(device) != .SUCCESS) return;
    defer _ = linux.close(@intCast(device));
    var buffer: [action_size_max + 1]u8 = undefined;
    const result = while (true) {
        const waited = linux.ioctl(@intCast(device), ioctl_wait_action, @intFromPtr(&buffer));
        if (linux.errno(waited) == .INTR) continue;
        if (linux.errno(waited) != .SUCCESS) return;
        if (waited == 0) continue; // Woken without an action.
        break waited;
    };
    const action = buffer[0..result];
    if (!std.mem.startsWith(u8, action, cmdline_action)) return;
    const line = action[cmdline_action.len..];
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd = linux.open(sdk.timeline_cmdline_path ++ ".part", flags, 0o644);
    if (linux.errno(fd) != .SUCCESS) return;
    _ = linux.write(@intCast(fd), line.ptr, line.len);
    _ = linux.close(@intCast(fd));
    _ = linux.rename(sdk.timeline_cmdline_path ++ ".part", sdk.timeline_cmdline_path);
}

const cmdline_action = "det:cmdline ";

fn send(arguments: []const u8) u8 {
    const space = std.mem.indexOfScalar(u8, arguments, ' ') orelse return 2;
    var path_buffer: [256]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{arguments[0..space]}, 0) catch return 2;
    const encoded = std.mem.trim(u8, arguments[space + 1 ..], " \n");
    var bytes_buffer: [action_size_max]u8 = undefined;
    const decoder = std.base64.standard.Decoder;
    const size = decoder.calcSizeForSlice(encoded) catch return 2;
    if (size > bytes_buffer.len) return 2;
    decoder.decode(bytes_buffer[0..size], encoded) catch return 2;
    // A FIFO's reader holds it open (det-nrepl-relay serve): opened, never waited on.
    const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .NONBLOCK = true, .APPEND = true, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return 1;
    defer _ = linux.close(@intCast(fd));
    const written = linux.write(@intCast(fd), &bytes_buffer, size);
    if (linux.errno(written) != .SUCCESS or written != size) return 1;
    return 0;
}

/// Unblock `det-composer`'s post-setup FIFO (`/run/det-program-go`). Blocking open ensures
/// that even if `det-agent` is scheduled before `det-composer` enters `open(O_RDONLY)`, it
/// waits cleanly instead of failing with ENXIO.
fn program_go_release() void {
    const fd = while (true) {
        const r = linux.open(program_go_path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
        if (linux.errno(r) == .INTR) continue;
        break r;
    };
    if (linux.errno(fd) != .SUCCESS) return;
    defer _ = linux.close(@intCast(fd));
    _ = linux.write(@intCast(fd), "go\n", 3);
}

/// Default nREPL port when a Clojure scenario node does not specify `ready.tcp`.
const default_nrepl_port: u16 = 7888;

/// Extract `<main-ns>` from a packed Clojure program header (`tools/program_pack.zig`:
/// `clojure.main -m <main-ns> "$@"`). Returns null for native/Zig/jank binaries.
fn clojure_main_ns_parse(header: []const u8) ?[]const u8 {
    const marker = "clojure.main -m ";
    const pos = std.mem.indexOf(u8, header, marker) orelse return null;
    const rest = header[pos + marker.len ..];
    var end: usize = 0;
    while (end < rest.len) : (end += 1) {
        const c = rest[end];
        if ((c >= 'a' and c <= 'z') or (c >= 'A' and c <= 'Z') or (c >= '0' and c <= '9') or
            c == '.' or c == '-' or c == '_')
        {
            continue;
        }
        break;
    }
    if (end == 0 or end > 240) return null;
    return rest[0..end];
}

const CljEntry = struct { name: []const u8, data: []const u8 };

/// Parse uncompressed (stored) `.clj` workload entries from a `det-program-pack` JAR, skipping
/// `determinismo/` SDK sources and placing `<main_ns>` last so helper namespaces load first.
fn zip_entries_clj(arena: std.mem.Allocator, jar: []const u8, main_ns: []const u8) ![]CljEntry {
    const sig = "\x50\x4b\x03\x04";
    var pos = std.mem.indexOf(u8, jar, sig) orelse return &.{};
    var entries: std.ArrayList(CljEntry) = .empty;
    while (pos + 30 <= jar.len and std.mem.eql(u8, jar[pos..][0..4], sig)) {
        const method = std.mem.readInt(u16, jar[pos + 8 ..][0..2], .little);
        const comp_size = std.mem.readInt(u32, jar[pos + 18 ..][0..4], .little);
        const name_len = std.mem.readInt(u16, jar[pos + 26 ..][0..2], .little);
        const extra_len = std.mem.readInt(u16, jar[pos + 28 ..][0..2], .little);
        const data_start = pos + 30 + name_len + extra_len;
        const data_end = data_start + comp_size;
        if (data_end > jar.len) break;
        const name = jar[pos + 30 ..][0..name_len];
        if (method == 0 and std.mem.endsWith(u8, name, ".clj") and
            !std.mem.startsWith(u8, name, "determinismo/"))
        {
            try entries.append(arena, .{ .name = name, .data = jar[data_start..data_end] });
        }
        pos = data_end;
    }
    var main_buf: [256]u8 = undefined;
    const main_path = clj_ns_to_path(&main_buf, main_ns);
    // Deterministic order: non-main entries alphabetically, then main_path last.
    std.mem.sort(CljEntry, entries.items, main_path, struct {
        fn less(mp: []const u8, a: CljEntry, b: CljEntry) bool {
            const a_main = std.mem.eql(u8, a.name, mp);
            const b_main = std.mem.eql(u8, b.name, mp);
            if (a_main != b_main) return !a_main;
            return std.mem.lessThan(u8, a.name, b.name);
        }
    }.less);
    return entries.items;
}

fn clj_ns_to_path(buf: *[256]u8, main_ns: []const u8) []const u8 {
    var i: usize = 0;
    for (main_ns) |c| {
        if (i + 4 >= buf.len) break;
        buf[i] = switch (c) {
            '-' => '_',
            '.' => '/',
            else => c,
        };
        i += 1;
    }
    @memcpy(buf[i..][0..4], ".clj");
    return buf[0 .. i + 4];
}

fn clj_path_to_ns(buf: *[256]u8, path: []const u8) []const u8 {
    const trimmed = if (std.mem.endsWith(u8, path, ".clj")) path[0 .. path.len - 4] else path;
    var i: usize = 0;
    for (trimmed) |c| {
        if (i >= buf.len) break;
        buf[i] = switch (c) {
            '/' => '.',
            '_' => '-',
            else => c,
        };
        i += 1;
    }
    return buf[0..i];
}

// Minimal bencode helpers (matching guest/runtime/nrepl_relay.zig) for standard nREPL messages.
fn bencode_value_end(bytes: []const u8, at: usize) error{ Incomplete, BadBencode }!usize {
    if (at >= bytes.len) return error.Incomplete;
    switch (bytes[at]) {
        'i' => {
            const end = std.mem.indexOfScalarPos(u8, bytes, at, 'e') orelse return error.Incomplete;
            return end + 1;
        },
        'l', 'd' => {
            var p = at + 1;
            while (true) {
                if (p >= bytes.len) return error.Incomplete;
                if (bytes[p] == 'e') return p + 1;
                p = try bencode_value_end(bytes, p);
            }
        },
        '0'...'9' => {
            const colon = std.mem.indexOfScalarPos(u8, bytes, at, ':') orelse return error.Incomplete;
            const size = std.fmt.parseInt(usize, bytes[at..colon], 10) catch return error.BadBencode;
            if (colon + 1 + size > bytes.len) return error.Incomplete;
            return colon + 1 + size;
        },
        else => return error.BadBencode,
    }
}

fn bencode_string_of(value: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, value, ':') orelse return null;
    if (colon == 0 or !std.ascii.isDigit(value[0])) return null;
    return value[colon + 1 ..];
}

fn bencode_field_string(reply: []const u8, wanted: []const u8) ?[]const u8 {
    if (reply.len < 2 or reply[0] != 'd') return null;
    var p: usize = 1;
    while (p < reply.len and reply[p] != 'e') {
        const key_end = bencode_value_end(reply, p) catch return null;
        const key = bencode_string_of(reply[p..key_end]) orelse return null;
        const val_end = bencode_value_end(reply, key_end) catch return null;
        if (std.mem.eql(u8, key, wanted)) return bencode_string_of(reply[key_end..val_end]);
        p = val_end;
    }
    return null;
}

fn bencode_status_has(reply: []const u8, wanted: []const u8) bool {
    if (reply.len < 2 or reply[0] != 'd') return false;
    var p: usize = 1;
    while (p < reply.len and reply[p] != 'e') {
        const key_end = bencode_value_end(reply, p) catch return false;
        const key = bencode_string_of(reply[p..key_end]) orelse return false;
        const val_end = bencode_value_end(reply, key_end) catch return false;
        if (std.mem.eql(u8, key, "status") and reply[key_end] == 'l') {
            var item = key_end + 1;
            while (item < val_end - 1) {
                const item_end = bencode_value_end(reply, item) catch return false;
                if (bencode_string_of(reply[item..item_end])) |text| {
                    if (std.mem.eql(u8, text, wanted)) return true;
                }
                item = item_end;
            }
        }
        p = val_end;
    }
    return false;
}

fn bencode_write_str(out: *std.ArrayList(u8), arena: std.mem.Allocator, s: []const u8) !void {
    var len_buf: [32]u8 = undefined;
    const prefix = std.fmt.bufPrint(&len_buf, "{d}:", .{s.len}) catch unreachable;
    try out.appendSlice(arena, prefix);
    try out.appendSlice(arena, s);
}

fn socket_write_all(sock: linux.fd_t, data: []const u8) bool {
    var sent: usize = 0;
    while (sent < data.len) {
        const w = linux.write(sock, data[sent..].ptr, data.len - sent);
        if (linux.errno(w) == .INTR) continue;
        if (linux.errno(w) != .SUCCESS or w == 0) return false;
        sent += w;
    }
    return true;
}

const NreplReply = struct {
    ok: bool,
    new_session: ?[]const u8 = null,
    err_text: ?[]const u8 = null,
    out_text: ?[]const u8 = null,
};

/// Send one bencoded nREPL message and drain replies until `status` contains `"done"`.
fn nrepl_exchange(
    arena: std.mem.Allocator,
    sock: linux.fd_t,
    rx_buf: *std.ArrayList(u8),
    rx_start: *usize,
    message: []const u8,
) NreplReply {
    if (!socket_write_all(sock, message)) return .{ .ok = false, .err_text = "write_failed" };
    var had_err = false;
    var session: ?[]const u8 = null;
    var err_text: ?[]const u8 = null;
    var out_buf: std.ArrayList(u8) = .empty;
    var chunk: [4096]u8 = undefined;
    while (true) {
        while (true) {
            const end = bencode_value_end(rx_buf.items, rx_start.*) catch |err| switch (err) {
                error.Incomplete => break,
                error.BadBencode => return .{ .ok = false, .err_text = "bad_bencode" },
            };
            const reply = rx_buf.items[rx_start.*..end];
            rx_start.* = end;
            if (bencode_field_string(reply, "new-session")) |sid| {
                session = arena.dupe(u8, sid) catch session;
            }
            if (bencode_field_string(reply, "out")) |o| {
                if (out_buf.items.len + o.len <= (1 << 20)) {
                    out_buf.appendSlice(arena, o) catch {};
                }
            }
            if (bencode_field_string(reply, "ex") != null or
                bencode_field_string(reply, "root-ex") != null or
                bencode_status_has(reply, "eval-error"))
            {
                had_err = true;
            }
            if (bencode_field_string(reply, "err")) |e| {
                if (err_text == null) err_text = arena.dupe(u8, e) catch null;
            } else if (bencode_field_string(reply, "ex")) |e| {
                if (err_text == null) err_text = arena.dupe(u8, e) catch null;
            }
            if (bencode_status_has(reply, "done")) {
                return .{
                    .ok = !had_err,
                    .new_session = session,
                    .err_text = err_text,
                    .out_text = if (out_buf.items.len > 0) out_buf.items else null,
                };
            }
        }
        // Compact consumed prefix before reading more.
        if (rx_start.* > 0) {
            const rem = rx_buf.items.len - rx_start.*;
            if (rem > 0) std.mem.copyForwards(u8, rx_buf.items[0..rem], rx_buf.items[rx_start.*..]);
            rx_buf.items.len = rem;
            rx_start.* = 0;
        }
        const r = linux.read(sock, &chunk, chunk.len);
        if (linux.errno(r) == .INTR) continue;
        if (linux.errno(r) != .SUCCESS or r == 0) return .{ .ok = false, .err_text = "eof" };
        rx_buf.appendSlice(arena, chunk[0..r]) catch return .{ .ok = false, .err_text = "oom" };
    }
}

const ClojureReloadResult = enum { reloaded, no_server, failed };

fn write_atomic_file(part: [:0]const u8, final: [:0]const u8, data: []const u8) bool {
    _ = linux.mkdir(program_override_dir, 0o755);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd_raw = linux.open(part, flags, 0o644);
    if (linux.errno(fd_raw) != .SUCCESS) return false;
    const fd: linux.fd_t = @intCast(fd_raw);
    var offset: usize = 0;
    var ok = true;
    while (offset < data.len) {
        const w = linux.write(fd, data[offset..].ptr, data.len - offset);
        if (linux.errno(w) == .INTR) continue;
        if (linux.errno(w) != .SUCCESS or w == 0) {
            ok = false;
            break;
        }
        offset += w;
    }
    _ = linux.close(fd);
    if (ok) {
        if (linux.errno(linux.rename(part, final)) != .SUCCESS) ok = false;
    }
    if (!ok) _ = linux.unlink(part);
    return ok;
}

fn read_fd_all(arena: std.mem.Allocator, fd: linux.fd_t, max_bytes: usize) []u8 {
    var out: std.ArrayList(u8) = .empty;
    var buf: [4096]u8 = undefined;
    while (out.items.len < max_bytes) {
        const want = @min(buf.len, max_bytes - out.items.len);
        const r = linux.read(fd, &buf, want);
        if (linux.errno(r) == .INTR) continue;
        if (linux.errno(r) != .SUCCESS or r == 0) break;
        out.appendSlice(arena, buf[0..r]) catch break;
    }
    return out.items;
}

/// Reload workload `.clj` entries into `node_name`'s standard nREPL server (`127.0.0.1:<port>`)
/// using standard nREPL `clone` -> `load-file` -> `eval` (describe scenarios) -> `close` messages
/// inside the node's netns.
fn clojure_reload_node(
    arena: std.mem.Allocator,
    node_name: []const u8,
    pid: linux.pid_t,
    port: u16,
    entries: []const CljEntry,
    main_ns: []const u8,
    desc_out: *?[]const u8,
) ClojureReloadResult {
    var net_buf: [64]u8 = undefined;
    const net_path = std.fmt.bufPrintSentinel(&net_buf, "/proc/{d}/ns/net", .{pid}, 0) catch return .failed;
    const net_raw = linux.open(net_path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(net_raw) != .SUCCESS) return .no_server;
    const net_fd: linux.fd_t = @intCast(net_raw);
    defer _ = linux.close(net_fd);

    var err_pipe: [2]linux.fd_t = .{ -1, -1 };
    if (linux.errno(linux.pipe2(&err_pipe, .{ .CLOEXEC = true })) != .SUCCESS) return .failed;
    var desc_pipe: [2]linux.fd_t = .{ -1, -1 };
    if (linux.errno(linux.pipe2(&desc_pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
        _ = linux.close(err_pipe[0]);
        _ = linux.close(err_pipe[1]);
        return .failed;
    }

    const child = linux.fork();
    if (linux.errno(child) != .SUCCESS) {
        _ = linux.close(err_pipe[0]);
        _ = linux.close(err_pipe[1]);
        _ = linux.close(desc_pipe[0]);
        _ = linux.close(desc_pipe[1]);
        return .failed;
    }
    if (child == 0) {
        _ = linux.close(err_pipe[0]);
        _ = linux.close(desc_pipe[0]);
        if (linux.errno(linux.setns(net_fd, linux.CLONE.NEWNET)) != .SUCCESS) linux.exit_group(10);
        const sock_raw = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
        if (linux.errno(sock_raw) != .SUCCESS) linux.exit_group(11);
        const sock: linux.fd_t = @intCast(sock_raw);
        const timeout = linux.timeval{ .sec = 30, .usec = 0 };
        _ = linux.setsockopt(sock, linux.SOL.SOCKET, linux.SO.RCVTIMEO, @ptrCast(&timeout), @sizeOf(linux.timeval));
        _ = linux.setsockopt(sock, linux.SOL.SOCKET, linux.SO.SNDTIMEO, @ptrCast(&timeout), @sizeOf(linux.timeval));
        const addr: linux.sockaddr.in = .{
            .port = std.mem.nativeToBig(u16, port),
            .addr = std.mem.nativeToBig(u32, 0x7f000001),
        };
        const conn_res = linux.connect(sock, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
        if (linux.errno(conn_res) != .SUCCESS) {
            if (linux.errno(conn_res) == .CONNREFUSED) linux.exit_group(2);
            linux.exit_group(3);
        }

        var rx_buf: std.ArrayList(u8) = .empty;
        var rx_start: usize = 0;

        // 1. Standard nREPL clone to obtain a clean session.
        const clone_res = nrepl_exchange(arena, sock, &rx_buf, &rx_start, "d2:id1:02:op5:clonee");
        const sid = clone_res.new_session orelse {
            if (clone_res.err_text) |e| _ = linux.write(err_pipe[1], e.ptr, e.len);
            linux.exit_group(12);
        };

        var main_path_buf: [256]u8 = undefined;
        const main_path = clj_ns_to_path(&main_path_buf, main_ns);

        // 2. Standard nREPL load-file for each workload .clj entry (helpers first, main last).
        var msg: std.ArrayList(u8) = .empty;
        for (entries, 0..) |entry, idx| {
            msg.clearRetainingCapacity();
            const base = if (std.mem.lastIndexOfScalar(u8, entry.name, '/')) |s| entry.name[s + 1 ..] else entry.name;
            var id_buf: [32]u8 = undefined;
            const id_str = std.fmt.bufPrint(&id_buf, "load-{d}", .{idx + 1}) catch "load";
            // Keys in strict bencode lexicographical order: file, file-name, file-path, id, op, session.
            msg.appendSlice(arena, "d4:file") catch linux.exit_group(14);
            bencode_write_str(&msg, arena, entry.data) catch linux.exit_group(14);
            msg.appendSlice(arena, "9:file-name") catch linux.exit_group(14);
            bencode_write_str(&msg, arena, base) catch linux.exit_group(14);
            msg.appendSlice(arena, "9:file-path") catch linux.exit_group(14);
            bencode_write_str(&msg, arena, entry.name) catch linux.exit_group(14);
            msg.appendSlice(arena, "2:id") catch linux.exit_group(14);
            bencode_write_str(&msg, arena, id_str) catch linux.exit_group(14);
            msg.appendSlice(arena, "2:op9:load-file7:session") catch linux.exit_group(14);
            bencode_write_str(&msg, arena, sid) catch linux.exit_group(14);
            msg.append(arena, 'e') catch linux.exit_group(14);

            const res = nrepl_exchange(arena, sock, &rx_buf, &rx_start, msg.items);
            if (!res.ok) {
                if (res.err_text) |e| _ = linux.write(err_pipe[1], e.ptr, e.len);
                _ = linux.close(sock);
                linux.exit_group(1);
            }

            // If this is a helper namespace (not main), mark it in *loaded-libs* via standard eval
            // so `(:require ...)` in main-ns uses the newly loaded namespace instead of stale AOT classes.
            if (!std.mem.eql(u8, entry.name, main_path)) {
                var ns_buf: [256]u8 = undefined;
                const helper_ns = clj_path_to_ns(&ns_buf, entry.name);
                var code_buf: [384]u8 = undefined;
                const code = std.fmt.bufPrint(
                    &code_buf,
                    "(when (find-ns '{s}) (dosync (commute @#'clojure.core/*loaded-libs* conj '{s})))",
                    .{ helper_ns, helper_ns },
                ) catch continue;
                msg.clearRetainingCapacity();
                msg.appendSlice(arena, "d4:code") catch continue;
                bencode_write_str(&msg, arena, code) catch continue;
                msg.appendSlice(arena, "2:id3:reg2:op4:eval7:session") catch continue;
                bencode_write_str(&msg, arena, sid) catch continue;
                msg.append(arena, 'e') catch continue;
                _ = nrepl_exchange(arena, sock, &rx_buf, &rx_start, msg.items);
            }
        }

        // 3. Emit refreshed scenario command list JSON via standard nREPL eval so det-composer
        //    picks up newly added or removed commands without a restart.
        var desc_code_buf: [768]u8 = undefined;
        if (std.fmt.bufPrint(
            &desc_code_buf,
            "(do (require 'determinismo.json)" ++
                " (when-let [v (resolve (symbol \"{s}\" \"program\"))]" ++
                " (when (map? @v)" ++
                " (print (determinismo.json/write-str" ++
                " {{:scenarios (for [s (:scenarios @v)]" ++
                " {{:name (:name s)" ++
                " :commands (for [c (:commands s)]" ++
                " {{:kind (:kind c) :name (:name c) :workload (boolean (:workload c))}})}})}}" ++
                " true))" ++
                " (flush))))",
            .{main_ns},
        )) |desc_code| {
            msg.clearRetainingCapacity();
            if (msg.appendSlice(arena, "d4:code")) |_| {
                bencode_write_str(&msg, arena, desc_code) catch {};
                msg.appendSlice(arena, "2:id4:desc2:op4:eval7:session") catch {};
                bencode_write_str(&msg, arena, sid) catch {};
                msg.append(arena, 'e') catch {};
                const desc_res = nrepl_exchange(arena, sock, &rx_buf, &rx_start, msg.items);
                if (desc_res.ok) {
                    if (desc_res.out_text) |json_text| {
                        var off: usize = 0;
                        while (off < json_text.len) {
                            const w = linux.write(desc_pipe[1], json_text[off..].ptr, json_text.len - off);
                            if (linux.errno(w) == .INTR) continue;
                            if (linux.errno(w) != .SUCCESS or w == 0) break;
                            off += w;
                        }
                    }
                }
            } else |_| {}
        } else |_| {}

        // 4. Standard nREPL close.
        msg.clearRetainingCapacity();
        msg.appendSlice(arena, "d2:id5:close2:op5:close7:session") catch {};
        bencode_write_str(&msg, arena, sid) catch {};
        msg.append(arena, 'e') catch {};
        _ = nrepl_exchange(arena, sock, &rx_buf, &rx_start, msg.items);
        _ = linux.close(sock);
        _ = linux.close(desc_pipe[1]);
        linux.exit_group(0);
    }

    _ = linux.close(err_pipe[1]);
    _ = linux.close(desc_pipe[1]);
    const desc_bytes = read_fd_all(arena, desc_pipe[0], 1 << 20);
    _ = linux.close(desc_pipe[0]);
    var err_buf: [1024]u8 = undefined;
    var err_len: usize = 0;
    while (err_len < err_buf.len) {
        const r = linux.read(err_pipe[0], err_buf[err_len..].ptr, err_buf.len - err_len);
        if (linux.errno(r) == .INTR) continue;
        if (linux.errno(r) != .SUCCESS or r == 0) break;
        err_len += r;
    }
    _ = linux.close(err_pipe[0]);
    var status: i32 = 0;
    while (true) {
        const w = linux.wait4(@intCast(child), &status, 0, null);
        if (linux.errno(w) == .INTR) continue;
        break;
    }
    const code: u8 = if (linux.W.IFEXITED(@bitCast(status))) linux.W.EXITSTATUS(@bitCast(status)) else 255;
    if (code == 0) {
        const trimmed = std.mem.trim(u8, desc_bytes, " \t\r\n");
        if (trimmed.len > 0 and trimmed[0] == '{' and desc_out.* == null) {
            desc_out.* = trimmed;
        }
        return .reloaded;
    }
    if (code == 2) return .no_server;
    sdk.event("program_reload_error", .{
        .node = node_name,
        .status = code,
        .output = std.mem.trimEnd(u8, err_buf[0..err_len], "\r\n"),
    });
    return .failed;
}

fn file_read_all(arena: std.mem.Allocator, path: [:0]const u8, max_bytes: usize) ?[]u8 {
    const fd_raw = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd_raw) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(fd_raw);
    defer _ = linux.close(fd);
    var out: std.ArrayList(u8) = .empty;
    var buf: [16 * 1024]u8 = undefined;
    while (true) {
        const r = linux.read(fd, &buf, buf.len);
        if (linux.errno(r) == .INTR) continue;
        if (linux.errno(r) != .SUCCESS) return null;
        if (r == 0) break;
        if (out.items.len + r > max_bytes) return null;
        out.appendSlice(arena, buf[0..r]) catch return null;
    }
    return out.items;
}

/// If `/run/det/program` is a packed Clojure program, reload its `.clj` sources into every
/// running scenario node's standard nREPL server (`load-file`), and write the refreshed
/// scenario commands JSON to `/run/det/commands.json`.
fn clojure_reload_if_packed() struct { ok: bool, reloaded: u32, packed_clj: bool } {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const bytes = file_read_all(arena, program_override_path, 16 << 20) orelse return .{ .ok = true, .reloaded = 0, .packed_clj = false };
    const header = bytes[0..@min(bytes.len, 2048)];
    const main_ns = clojure_main_ns_parse(header) orelse return .{ .ok = true, .reloaded = 0, .packed_clj = false };
    const entries = zip_entries_clj(arena, bytes, main_ns) catch return .{ .ok = false, .reloaded = 0, .packed_clj = true };
    if (entries.len == 0) return .{ .ok = false, .reloaded = 0, .packed_clj = true };

    const system = nodes.system_load(arena) catch return .{ .ok = true, .reloaded = 0, .packed_clj = true };
    var seen: [16][]const u8 = undefined;
    var seen_count: usize = 0;
    var reloaded: u32 = 0;
    var ok = true;
    var desc_json: ?[]const u8 = null;
    for (system.scenarios) |scenario| {
        const node_name = scenario.node orelse continue;
        var dup = false;
        for (seen[0..seen_count]) |prev| {
            if (std.mem.eql(u8, prev, node_name)) {
                dup = true;
                break;
            }
        }
        if (dup) continue;
        if (seen_count < seen.len) {
            seen[seen_count] = node_name;
            seen_count += 1;
        }
        const pid = nodes.pid_read(node_name) orelse {
            sdk.event("program_reload_error", .{ .node = node_name, .reason = "node_down" });
            ok = false;
            continue;
        };
        const port: u16 = blk: {
            if (system.node(node_name)) |node| {
                if (node.ready) |ready| {
                    if (ready.tcp != 0) break :blk ready.tcp;
                }
            }
            break :blk default_nrepl_port;
        };
        switch (clojure_reload_node(arena, node_name, pid, port, entries, main_ns, &desc_json)) {
            .reloaded => reloaded += 1,
            .no_server => {},
            .failed => ok = false,
        }
    }
    if (ok) {
        if (desc_json) |json_text| {
            _ = write_atomic_file(commands_override_part, commands_override_path, json_text);
        }
    }
    return .{ .ok = ok, .reloaded = reloaded, .packed_clj = true };
}

/// For native (Zig/etc.) hot-swapped programs in `/run/det/program`, run `--describe` and write
/// the resulting description JSON to `/run/det/commands.json` so `det-composer` immediately sees
/// newly added or removed commands (both at `t=0` and mid-timeline).
fn native_describe_to_file() void {
    var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var out_pipe: [2]linux.fd_t = .{ -1, -1 };
    if (linux.errno(linux.pipe2(&out_pipe, .{ .CLOEXEC = true })) != .SUCCESS) return;
    const child = linux.fork();
    if (linux.errno(child) != .SUCCESS) {
        _ = linux.close(out_pipe[0]);
        _ = linux.close(out_pipe[1]);
        return;
    }
    if (child == 0) {
        _ = linux.close(out_pipe[0]);
        _ = linux.dup2(out_pipe[1], 1);
        _ = linux.close(out_pipe[1]);
        const devnull = linux.open("/dev/null", .{ .ACCMODE = .RDWR }, 0);
        if (linux.errno(devnull) == .SUCCESS) {
            _ = linux.dup2(@intCast(devnull), 0);
            _ = linux.dup2(@intCast(devnull), 2);
            if (@as(linux.fd_t, @intCast(devnull)) > 2) _ = linux.close(@intCast(devnull));
        }
        const argv = [_:null]?[*:0]const u8{ program_override_path.ptr, "--describe", null };
        const envp = [_:null]?[*:0]const u8{ "PATH=/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin", null };
        _ = linux.execve(program_override_path, &argv, &envp);
        linux.exit_group(127);
    }
    _ = linux.close(out_pipe[1]);
    const raw = read_fd_all(arena, out_pipe[0], 4 << 20);
    _ = linux.close(out_pipe[0]);
    var status: i32 = 0;
    while (true) {
        const w = linux.wait4(@intCast(child), &status, 0, null);
        if (linux.errno(w) == .INTR) continue;
        break;
    }
    if (!linux.W.IFEXITED(@bitCast(status)) or linux.W.EXITSTATUS(@bitCast(status)) != 0) return;
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len > 0 and trimmed[0] == '{') {
        _ = write_atomic_file(commands_override_part, commands_override_path, trimmed);
    }
}

test clojure_main_ns_parse {
    const sample =
        \\#!/bin/sh
        \\exec java -cp "$0:$classpath" clojure.main -m slatedb-clj-workload "$@"
        \\PK\x03\x04
    ;
    try std.testing.expectEqualStrings("slatedb-clj-workload", clojure_main_ns_parse(sample).?);
    try std.testing.expect(clojure_main_ns_parse("\x7fELF\x02\x01\x01\x00") == null);
}

test "bencode helpers" {
    const reply = "d2:id1:011:new-session4:s1236:statusl4:doneee";
    try std.testing.expectEqual(reply.len, try bencode_value_end(reply, 0));
    try std.testing.expectEqualStrings("s123", bencode_field_string(reply, "new-session").?);
    try std.testing.expect(bencode_status_has(reply, "done"));
    try std.testing.expect(!bencode_status_has(reply, "eval-error"));
}

/// Stream a replacement test program binary straight from the host over `DET_OP_ACTION`
/// into `/run/det/program` (atomic rename, mode 0755) without base64 or fork/exec.
/// Payload `"B"` = setup snapshot (composer parked on FIFO); `"BM"` = mid-timeline branch
/// point (freezes scenario processes during the atomic swap so no spawn races the rename).
/// For packed Clojure programs (`det-program-pack`), sends standard nREPL `load-file` messages
/// to each running scenario node's nREPL server before emitting `program_swapped`.
fn program_put_stream(device: linux.fd_t, begin: []const u8) void {
    const mid_timeline = std.mem.eql(u8, begin, "BM");
    if (mid_timeline) _ = scenario_pause();
    defer if (mid_timeline) {
        _ = scenario_resume();
    };
    _ = linux.mkdir(program_override_dir, 0o755);
    const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true };
    const fd_raw = linux.open(program_override_part, flags, 0o755);
    if (linux.errno(fd_raw) != .SUCCESS) {
        sdk.event("program_swapped", .{ .ok = false, .bytes = 0, .reloaded = 0 });
        return;
    }
    const fd: linux.fd_t = @intCast(fd_raw);
    var total: u64 = 0;
    var ok = true;
    var buf: [action_size_max + 1]u8 = undefined;
    while (true) {
        const res = linux.ioctl(device, ioctl_wait_action, @intFromPtr(&buf));
        if (linux.errno(res) == .INTR) continue;
        if (linux.errno(res) != .SUCCESS) {
            ok = false;
            break;
        }
        if (res == 0) continue;
        const msg = buf[0..res];
        if (!std.mem.startsWith(u8, msg, put_prefix)) {
            ok = false;
            break;
        }
        const rest = msg[put_prefix.len..];
        if (rest.len == 0) {
            ok = false;
            break;
        }
        if (rest[0] == 'D') {
            var data = rest[1..];
            while (data.len > 0) {
                const w = linux.write(fd, data.ptr, data.len);
                if (linux.errno(w) == .INTR) continue;
                if (linux.errno(w) != .SUCCESS or w == 0) {
                    ok = false;
                    break;
                }
                total += w;
                data = data[w..];
            }
            if (!ok) break;
        } else if (rest[0] == 'E') {
            break;
        } else {
            ok = false;
            break;
        }
    }
    _ = linux.fchmod(fd, 0o755);
    _ = linux.close(fd);
    if (ok) {
        if (linux.errno(linux.rename(program_override_part, program_override_path)) != .SUCCESS) {
            ok = false;
        }
    }
    if (!ok) _ = linux.unlink(program_override_part);
    var reloaded: u32 = 0;
    if (ok) {
        const res = clojure_reload_if_packed();
        reloaded = res.reloaded;
        if (!res.ok) ok = false;
        if (ok and !res.packed_clj) native_describe_to_file();
    }
    sdk.event("program_swapped", .{ .ok = ok, .bytes = total, .reloaded = reloaded });
}

const action_size_max = sdk.message_size_max;
/// Output travels in events, which are JSON-escaped: keep chunks well under the event limit.
const output_chunk_size = 1024;
/// How much of a command its exec_start event shows.
const command_shown_max = 512;
const ioctl_wait_action = 0xde01;
const actions_max = 1_000_000;
const output_chunks_max = 1 << 20;
/// Exists while a command runs: det-init waits for it before ending the timeline, so that a
/// command at a moment near the end still finishes.
pub const busy_path = "/run/det-agent-busy";

pub fn main() !void {
    const device = linux.open(sdk.device_path, .{ .ACCMODE = .RDWR, .CLOEXEC = true }, 0);
    if (linux.errno(device) != .SUCCESS) return; // Not inside determinismo: nothing to serve.
    var action_buffer: [action_size_max + 1]u8 = undefined;
    for (0..actions_max) |_| {
        const buffer_address = @intFromPtr(&action_buffer);
        const result = linux.ioctl(@intCast(device), ioctl_wait_action, buffer_address);
        if (linux.errno(result) == .INTR) continue;
        if (linux.errno(result) != .SUCCESS) return error.WaitFailed;
        if (result == 0) continue; // Woken without an action.
        assert(result <= action_size_max);
        action_buffer[result] = 0;
        const action = action_buffer[0..result :0];
        if (std.mem.startsWith(u8, action, branch_action)) {
            // "det:branch" and, after a space, the node the branch aims its first fault at.
            const rest = action[branch_action.len..];
            // The branch's guest randomness: its parent's stream kept (the siblings then differ by
            // their faults and timing alone), or the kernel's generator reseeded (the programs'
            // fresh draws leave the parent's). A decision, learned from (random_config), never one
            // policy for every branch: Antithesis re-randomizes about 28% of its rollouts.
            if (sdk.random_config("entropy.branch_reseed", 2) == 1) kernel_reseed();
            faults.branch_request(if (rest.len > 1 and rest[0] == ' ') rest[1..] else "");
            continue;
        }
        background_reap();
        if (std.mem.eql(u8, action, reseed_action)) {
            kernel_reseed();
            faults.branch_request("");
            done(0, 0, false); // Not a command: id 0.
            continue;
        }
        if (std.mem.startsWith(u8, action, send_action)) {
            done(send(action[send_action.len..]), 0, false);
            continue;
        }
        if (std.mem.eql(u8, action, go_action)) {
            program_go_release();
            continue;
        }
        if (std.mem.startsWith(u8, action, put_prefix)) {
            program_put_stream(@intCast(device), action[put_prefix.len..]);
            continue;
        }
        if (std.mem.eql(u8, action, explore_here_action)) {
            // Not a command: id 0. A held machine's says itself done first (explore_here).
            if (explore_here()) |status| done(status, 0, false);
            continue;
        }
        if (std.mem.eql(u8, action, scenario_pause_action) or std.mem.eql(u8, action, scenario_resume_action)) {
            const paused = std.mem.eql(u8, action, scenario_pause_action);
            const moved = if (paused) scenario_pause() else scenario_resume();
            sdk.event(if (paused) "scenario_paused" else "scenario_resumed", .{ .processes = moved });
            done(0, 0, false); // Not a command: id 0.
            continue;
        }
        if (std.mem.eql(u8, action, hold_action) or std.mem.eql(u8, action, release_action)) {
            if (std.mem.eql(u8, action, hold_action)) {
                const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true };
                const hold = linux.open(hold_path, flags, 0o644);
                if (linux.errno(hold) == .SUCCESS) _ = linux.close(@intCast(hold));
            } else _ = linux.unlink(hold_path);
            done(0, 0, false); // Not a command: id 0.
            continue;
        }
        actions += 1;
        if (std.mem.startsWith(u8, action, frozen_action)) {
            const command = action[frozen_action.len.. :0];
            if (command.len == 0) continue;
            frozen_run(command, actions);
            continue;
        }
        if (std.mem.startsWith(u8, action, background_action)) {
            const command = action[background_action.len.. :0];
            if (command.len == 0) continue;
            const pid = linux.fork();
            if (pid == 0) {
                run(command, actions, true);
                linux.exit_group(0);
            }
            if (linux.errno(pid) != .SUCCESS) {
                sdk.event("exec_done", .{ .status = 126, .id = actions, .background = true });
            }
            continue;
        }
        run(action, actions, false);
    }
}

/// The guest kernel's random generator reseeded from a platform decision (composer.zig's
/// kernel_reseed, at setup_complete, does the same for every timeline).
fn kernel_reseed() void {
    const rnd_add_entropy = 0x40085203; // _IOW('R', 3, int[2])
    const rnd_reseed_crng = 0x5207; // _IO('R', 7)
    const seed_size = 32;
    var request: extern struct { bits: i32, size: i32, bytes: [seed_size]u8 } = .{
        .bits = seed_size * 8,
        .size = seed_size,
        .bytes = undefined,
    };
    sdk.random_bytes(&request.bytes);
    const fd = linux.open("/dev/urandom", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return;
    defer _ = linux.close(@intCast(fd));
    _ = linux.ioctl(@intCast(fd), rnd_add_entropy, @intFromPtr(&request));
    _ = linux.ioctl(@intCast(fd), rnd_reseed_crng, 0);
}

/// Commands started so far: each one's id.
var actions: u32 = 0;

/// Background commands that ended (their processes, the agent's children) are reaped.
/// `command` run with every process but the agent's own, det-init's and the kernel's held: the
/// nodes' cgroup frozen, and the root cgroup's processes (the runner, the composer, the fault
/// injector, the drivers and what they started, the sinks) moved into a cgroup of their own,
/// frozen too, and moved back after. The kernel's own work goes on (a journal commit in flight
/// completes), as do the agent's background commands. A command that enters a node (det-nodes
/// exec) waits for it: what it reads of a node is read from outside (/proc, the node's root under
/// /run/det/nodes).
fn frozen_run(command: [:0]const u8, id: u32) void {
    _ = linux.mkdir(held_cgroup, 0o755);
    // Again until none is left: a process not yet moved may fork meanwhile.
    for (0..8) |_| {
        if (procs_move(root_procs, held_cgroup ++ "/cgroup.procs", true) == 0) break;
    }
    const cgroups = [_][]const u8{ held_cgroup, nodes_cgroup };
    for (cgroups) |cgroup| freeze_write(cgroup, "1");
    // Frozen, but for a task inside the kernel, which freezes on its way out: no longer waited.
    for (0..100) |_| {
        if (frozen(held_cgroup) and (frozen(nodes_cgroup) or !exists(nodes_cgroup))) break;
        const pause: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&pause, null);
    }
    run(command, id, false);
    freeze_write(nodes_cgroup, "0");
    _ = procs_move_out(held_cgroup, root_procs);
}

/// The scenario's processes moved into scenario_cgroup and frozen: how many.
fn scenario_pause() u32 {
    _ = linux.mkdir(scenario_cgroup, 0o755);
    var moved: u32 = 0;
    // Again until none is left: a process not yet moved may fork meanwhile.
    for (0..8) |_| {
        const now = scenario_procs_move();
        moved += now;
        if (now == 0) break;
    }
    freeze_write(scenario_cgroup, "1");
    for (0..100) |_| {
        if (frozen(scenario_cgroup)) break;
        const pause: linux.timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
        _ = linux.nanosleep(&pause, null);
    }
    return moved;
}

/// Moved back to the root cgroup while still frozen, then thawed: how many.
/// Moving before writing `cgroup.freeze = 0` (and moving non-root-pidns processes first) closes a
/// race where thawing `det-faults` first let it move a freshly-cloned node child into `/nodes/<n>`
/// only for a stale `procs_move` write to yank that node back into root cgroup `0::/` (breaking
/// `pid_in_cgroup` and permanently skipping peer veth creation on subsequent restarts).
fn scenario_resume() u32 {
    return procs_move_out(scenario_cgroup, root_procs);
}

fn pid_ns_ino(pid: linux.pid_t) ?u64 {
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/ns/pid", .{pid}, 0) catch return null;
    var st: linux.Statx = undefined;
    if (linux.errno(linux.statx(linux.AT.FDCWD, path, 0, .{ .INO = true }, &st)) != .SUCCESS) return null;
    return st.ino;
}

/// Whether `pid` lives in det-init's (PID 1's) PID namespace. A freshly-cloned node process
/// (`CLONE_NEWPID`) still has comm `"det-faults"` while waiting on its startup pipe before
/// `cgroup_join` and `execve`, so excluding child PID namespaces prevents `scenario_pause` from
/// sweeping a starting node into `scenario_cgroup`.
fn in_root_pidns(pid: linux.pid_t) bool {
    const init_ino = pid_ns_ino(1) orelse return true;
    const target_ino = pid_ns_ino(pid) orelse return false;
    return target_ino == init_ino;
}

/// Moves every process out of a frozen cgroup back to `to` while `from_cgroup` stays frozen
/// (so migrating into an unfrozen `to` atomically moves and thaws each task without letting
/// `det-faults` run while a sibling PID is still queued), then clears `cgroup.freeze`.
fn procs_move_out(from_cgroup: []const u8, to: [:0]const u8) u32 {
    var from_buf: [96]u8 = undefined;
    const from = std.fmt.bufPrintSentinel(&from_buf, "{s}/cgroup.procs", .{from_cgroup}, 0) catch {
        freeze_write(from_cgroup, "0");
        return 0;
    };
    var moved: u32 = 0;
    // Pass 1: move any child-pidns tasks first while root-pidns managers (det-faults) stay frozen.
    moved += procs_move_filtered(from, to, .non_root_pidns_only);
    // Pass 2: move all remaining tasks while the cgroup is still frozen.
    moved += procs_move_filtered(from, to, .all);
    freeze_write(from_cgroup, "0");
    // Drain any stray task that failed migration while frozen.
    moved += procs_move_filtered(from, to, .all);
    return moved;
}

const MoveFilter = enum { all, non_root_pidns_only };

fn procs_move_filtered(from: [:0]const u8, to: [:0]const u8, filter: MoveFilter) u32 {
    var list_buffer: [64 * 1024]u8 = undefined;
    const fd = linux.open(from, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return 0;
    const size = linux.read(@intCast(fd), &list_buffer, list_buffer.len);
    _ = linux.close(@intCast(fd));
    if (linux.errno(size) != .SUCCESS) return 0;
    const target = linux.open(to, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(target) != .SUCCESS) return 0;
    defer _ = linux.close(@intCast(target));
    var moved: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, list_buffer[0..size], '\n');
    while (lines.next()) |line| {
        const pid = std.fmt.parseInt(linux.pid_t, line, 10) catch continue;
        if (filter == .non_root_pidns_only and in_root_pidns(pid)) continue;
        if (linux.errno(linux.write(@intCast(target), line.ptr, line.len)) == .SUCCESS) moved += 1;
    }
    return moved;
}

/// The root cgroup's processes that are the scenario's (scenario_of) moved into scenario_cgroup.
fn scenario_procs_move() u32 {
    var list_buffer: [64 * 1024]u8 = undefined;
    const fd = linux.open(root_procs, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return 0;
    const size = linux.read(@intCast(fd), &list_buffer, list_buffer.len);
    _ = linux.close(@intCast(fd));
    if (linux.errno(size) != .SUCCESS) return 0;
    const target = linux.open(scenario_cgroup ++ "/cgroup.procs", .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(target) != .SUCCESS) return 0;
    defer _ = linux.close(@intCast(target));
    var moved: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, list_buffer[0..size], '\n');
    while (lines.next()) |line| {
        const pid = std.fmt.parseInt(linux.pid_t, line, 10) catch continue;
        if (pid <= kthreadd or !scenario_of(pid)) continue;
        if (linux.errno(linux.write(@intCast(target), line.ptr, line.len)) == .SUCCESS) moved += 1;
    }
    return moved;
}

/// Whether `pid` or one of its parents (a few generations up) is one of scenario_comms.
fn scenario_of(pid: linux.pid_t) bool {
    if (!in_root_pidns(pid)) return false;
    var current = pid;
    for (0..16) |_| {
        var comm_buffer: [32]u8 = undefined;
        if (comm_of(current, &comm_buffer)) |comm| {
            if (scenario_comm(comm)) return true;
        }
        const parent = parent_of(current) orelse return false;
        if (parent <= 1) return false;
        current = parent;
    }
    return false;
}

fn scenario_comm(comm: []const u8) bool {
    for (scenario_comms) |name| if (std.mem.eql(u8, comm, name)) return true;
    return false;
}

test scenario_comm {
    try std.testing.expect(scenario_comm("det-faults"));
    try std.testing.expect(scenario_comm("program"));
    try std.testing.expect(!scenario_comm("det-sinks")); // Drains the nodes' output: never paused.
    try std.testing.expect(!scenario_comm("det-nodes"));
    try std.testing.expect(!scenario_comm("det-agent"));
}

/// A process's name (/proc/<pid>/comm, its newline dropped); null when gone.
fn comm_of(pid: linux.pid_t, buffer: *[32]u8) ?[]const u8 {
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/comm", .{pid}, 0) catch return null;
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    const size = linux.read(@intCast(fd), buffer, buffer.len);
    if (linux.errno(size) != .SUCCESS or size == 0) return null;
    return std.mem.trimEnd(u8, buffer[0..size], "\n");
}

/// Moves the processes `from` lists into the cgroup whose cgroup.procs is `to`: all of them, or
/// (`others_only`) all but det-init's, the agent's and its descendants', and the kernel's
/// threads (kthreadd's children: many let themselves be moved, never freeze, and the cgroup
/// would then never say it is frozen). Returns how many moved.
fn procs_move(from: [:0]const u8, to: [:0]const u8, others_only: bool) u32 {
    var list_buffer: [64 * 1024]u8 = undefined;
    const fd = linux.open(from, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return 0;
    const size = linux.read(@intCast(fd), &list_buffer, list_buffer.len);
    _ = linux.close(@intCast(fd));
    if (linux.errno(size) != .SUCCESS) return 0;
    const target = linux.open(to, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(target) != .SUCCESS) return 0;
    defer _ = linux.close(@intCast(target));
    const self = linux.getpid();
    var moved: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, list_buffer[0..size], '\n');
    while (lines.next()) |line| {
        const pid = std.fmt.parseInt(linux.pid_t, line, 10) catch continue;
        if (others_only and (pid <= kthreadd or pid == self or parent_of(pid) == kthreadd or
            descends_from(pid, self))) continue;
        if (linux.errno(linux.write(@intCast(target), line.ptr, line.len)) == .SUCCESS) moved += 1;
    }
    return moved;
}

/// Whether `ancestor` is among `pid`'s parents (a few generations up).
fn descends_from(pid: linux.pid_t, ancestor: linux.pid_t) bool {
    var current = pid;
    for (0..16) |_| {
        const parent = parent_of(current) orelse return false;
        if (parent == ancestor) return true;
        if (parent <= 1) return false;
        current = parent;
    }
    return false;
}

/// A process's parent, from /proc/<pid>/stat (after the command name's closing parenthesis).
fn parent_of(pid: linux.pid_t) ?linux.pid_t {
    var path_buffer: [32]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "/proc/{d}/stat", .{pid}, 0) catch return null;
    var buffer: [512]u8 = undefined;
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return null;
    defer _ = linux.close(@intCast(fd));
    const size = linux.read(@intCast(fd), &buffer, buffer.len);
    if (linux.errno(size) != .SUCCESS) return null;
    const text = buffer[0..size];
    const close = std.mem.lastIndexOfScalar(u8, text, ')') orelse return null;
    var fields = std.mem.tokenizeScalar(u8, text[close + 1 ..], ' ');
    _ = fields.next() orelse return null; // State.
    return std.fmt.parseInt(linux.pid_t, fields.next() orelse return null, 10) catch null;
}

fn freeze_write(cgroup: []const u8, value: []const u8) void {
    var path_buffer: [96]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/cgroup.freeze", .{cgroup}, 0) catch return;
    const fd = linux.open(path, .{ .ACCMODE = .WRONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return;
    defer _ = linux.close(@intCast(fd));
    _ = linux.write(@intCast(fd), value.ptr, value.len);
}

fn frozen(cgroup: []const u8) bool {
    var path_buffer: [96]u8 = undefined;
    const path = std.fmt.bufPrintSentinel(&path_buffer, "{s}/cgroup.events", .{cgroup}, 0) catch return false;
    var buffer: [256]u8 = undefined;
    const fd = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(fd) != .SUCCESS) return false;
    defer _ = linux.close(@intCast(fd));
    const size = linux.read(@intCast(fd), &buffer, buffer.len);
    if (linux.errno(size) != .SUCCESS) return false;
    return std.mem.indexOf(u8, buffer[0..size], "frozen 1") != null;
}

fn exists(path: []const u8) bool {
    var path_buffer: [96]u8 = undefined;
    const z = std.fmt.bufPrintSentinel(&path_buffer, "{s}", .{path}, 0) catch return false;
    return linux.errno(linux.access(z, 0)) == .SUCCESS;
}

fn background_reap() void {
    var status: i32 = 0;
    while (true) {
        const result = linux.wait4(-1, &status, linux.W.NOHANG, null);
        if (linux.errno(result) != .SUCCESS or result == 0) return;
    }
}

/// Runs one command line through /bin/sh, streaming its output as events. A background one
/// leaves the timeline's end alone (det-init waits only for the others: busy_path).
fn run(command: [:0]const u8, id: u32, background: bool) void {
    assert(command.len > 0);
    if (!background) {
        const flags: linux.O = .{ .ACCMODE = .WRONLY, .CREAT = true, .CLOEXEC = true };
        const busy = linux.open(busy_path, flags, 0o644);
        if (linux.errno(busy) == .SUCCESS) _ = linux.close(@intCast(busy));
    }
    defer if (!background) {
        _ = linux.unlink(busy_path);
    };
    // Long commands (inject's base64 chunks) are cut: the event must fit in one message.
    const shown = command[0..@min(command.len, command_shown_max)];
    if (background) {
        sdk.event("exec_start", .{ .command = shown, .size = command.len, .id = id, .background = true });
    } else {
        sdk.event("exec_start", .{ .command = shown, .size = command.len, .id = id });
    }
    var pipe: [2]linux.fd_t = undefined;
    if (linux.errno(linux.pipe2(&pipe, .{ .CLOEXEC = true })) != .SUCCESS) {
        done(126, id, background);
        return;
    }
    const pid = linux.fork();
    if (pid == 0) {
        _ = linux.dup2(pipe[1], 1);
        _ = linux.dup2(pipe[1], 2);
        const argv = [_:null]?[*:0]const u8{ "/bin/sh", "-c", command.ptr };
        const environment = [_:null]?[*:0]const u8{
            "PATH=/opt/determinismo/bin:/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:" ++
                "/sbin:/bin",
            "HOME=/root",
        };
        _ = linux.execve("/bin/sh", &argv, &environment);
        linux.exit_group(127);
    }
    _ = linux.close(pipe[1]);
    stream_output(pipe[0], id);
    _ = linux.close(pipe[0]);
    var status: i32 = 0;
    _ = linux.waitpid(@intCast(pid), &status, 0);
    const bits: u32 = @bitCast(status);
    const code = if (bits & 0x7f == 0) (bits >> 8) & 0xff else 128 + (bits & 0x7f);
    done(code, id, background);
}

fn done(status: u32, id: u32, background: bool) void {
    if (background) {
        sdk.event("exec_done", .{ .status = status, .id = id, .background = true });
    } else {
        sdk.event("exec_done", .{ .status = status, .id = id });
    }
}

fn stream_output(fd: linux.fd_t, id: u32) void {
    assert(fd >= 0);
    var chunk: [output_chunk_size]u8 = undefined;
    for (0..output_chunks_max) |_| {
        const result = linux.read(fd, &chunk, chunk.len);
        if (linux.errno(result) == .INTR) continue;
        if (linux.errno(result) != .SUCCESS) return;
        if (result == 0) return; // The command closed its output.
        sdk.event("exec_output", .{ .text = chunk[0..result], .id = id });
    }
}
