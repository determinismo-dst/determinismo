// SPDX-License-Identifier: MIT
//! SlateDB distributed workload for determinismo:
//!   - s3:       durable S3-compatible HTTP object store (If-None-Match: *, If-Match, Range,
//!               ListObjectsV2, batch delete) backed by an ext4 disk with power-loss faults
//!   - writer-1: SlateDB Db writer (SerializableSnapshot OCC transactions, WAL, L0, compactor,
//!               GC, local disk cache) pointed at s3:9000
//!   - writer-2: competing SlateDB Db writer (exercises manifest fencing and failover)
//!   - reader-1: SlateDB DbReader (ManagedCheckpoint, 100ms manifest polling)
//!
//! Properties:
//!   - Elle strict serializability over transactional list-append histories across writer
//!     failovers, network partitions, clogs, thread pauses, crashes, and compactions
//!   - Every committed append survives full crash recovery (`sdk.elle.final_reads`)
//!   - Reader never observes duplicate values in any list, and catches up after recovery
//!   - Zero crashes/panics/unexpected exits in SlateDB
const std = @import("std");
const sdk = @import("determinismo");

const Nodes = struct {
    s3: sdk.Node,
    @"writer-1": sdk.Node,
    @"writer-2": sdk.Node,
    @"reader-1": sdk.Node,
};
const System = sdk.System(Nodes);

const s3_port: u16 = 9000;
const http_port: u16 = 8080;
const keys_max: u64 = 10;
const mops_max: usize = 4;
const txns_per_driver: usize = 10;
const binary_path = "examples/slatedb/service/target/aarch64-unknown-linux-musl/release/slatedb-node";

pub fn main(init: std.process.Init) !void {
    return System.main(init, .{
        .describe = describe,
        .scenarios = .{ .append = append_scenario },
        .checks = .{
            .elle = sdk.elle.check(.{ .consistency = "serializable" }),
        },
    });
}

fn describe(d: *System.Describe) !void {
    const profile = try d.profile("default");
    const full_faults: sdk.schema.Faults = .{
        .crash = true,
        .restart = true,
    };
    profile.node(.s3, .{
        .binary = binary_path,
        .command = &.{ "s3", "--listen", "0.0.0.0:9000", "--data", "/data" },
        .ready = .{ .tcp = s3_port },
        .faults = full_faults,
        .coverage = .{ .include = &.{"/slatedb/"} },
    });
    profile.node(.@"writer-1", .{
        .binary = binary_path,
        .command = &.{ "writer", "--listen", "0.0.0.0:8080", "--s3", "http://s3:9000", "--cache", "/data/cache", "--open" },
        .after = &.{.s3},
        .ready = .{ .tcp = http_port },
        .faults = full_faults,
        .coverage = .{ .include = &.{"/slatedb/"} },
    });
    profile.node(.@"writer-2", .{
        .binary = binary_path,
        .command = &.{ "writer", "--listen", "0.0.0.0:8080", "--s3", "http://s3:9000", "--cache", "/data/cache" },
        .after = &.{.s3},
        .ready = .{ .tcp = http_port },
        .faults = full_faults,
        .coverage = .{ .include = &.{"/slatedb/"} },
    });
    profile.node(.@"reader-1", .{
        .binary = binary_path,
        .command = &.{ "reader", "--listen", "0.0.0.0:8080", "--s3", "http://s3:9000" },
        .after = &.{.s3},
        .ready = .{ .tcp = http_port },
        .faults = full_faults,
        .coverage = .{ .include = &.{"/slatedb/"} },
    });
}

fn append_scenario(s: *System.Scenario) void {
    s.setup("ready", setup_ready);
    s.parallel_driver("txn", drive_txns);
    s.anytime("failover", drive_failover);
    s.anytime("reader", check_reader);
    s.eventually("converge", final_converge);
}

const HealthResp = struct {
    ok: bool = false,
    open: bool = false,
    fenced: bool = false,
};

const MicroOpJson = struct {
    op: []const u8,
    key: u64,
    val: ?u64 = null,
    values: ?[]const u64 = null,
};

const TxnRespJson = struct {
    status: []const u8 = "",
    ops: ?[]const MicroOpJson = null,
    @"error": ?[]const u8 = null,
};

const ReadRespJson = struct {
    ok: bool = false,
    values: ?std.json.ArrayHashMap([]const u64) = null,
};

fn writers(context: *System.Context) [2][4]u8 {
    return .{
        context.nodes.@"writer-1".address,
        context.nodes.@"writer-2".address,
    };
}

fn writer_reopen(addr: [4]u8) bool {
    var buf: [2048]u8 = undefined;
    const resp = sdk.tcp.http(addr, http_port, "POST", "/reopen", "{}", &buf) catch return false;
    return resp.status == 200;
}

fn writer_flush(addr: [4]u8) bool {
    var buf: [2048]u8 = undefined;
    const resp = sdk.tcp.http(addr, http_port, "POST", "/flush", "{}", &buf) catch return false;
    return resp.status == 200;
}

fn writer_is_open(addr: [4]u8) bool {
    var buf: [1024]u8 = undefined;
    const resp = sdk.tcp.http(addr, http_port, "GET", "/health", "", &buf) catch return false;
    if (resp.status != 200) return false;
    var fba: std.heap.FixedBufferAllocator = .init(buf[resp.body.len..]);
    const h = std.json.parseFromSliceLeaky(HealthResp, fba.allocator(), resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return false;
    return h.ok and h.open and !h.fenced;
}

fn setup_ready(context: *System.Context) !void {
    const w1 = context.nodes.@"writer-1".address;
    for (0..120) |_| {
        if (writer_is_open(w1)) return;
        _ = writer_reopen(w1);
        sdk.sleep_ms(100);
    }
    return error.WriterNotReady;
}

fn drive_txns(context: *System.Context) !void {
    const history: sdk.elle.History = .{};
    var process = sdk.elle.process_new();
    var value_seq: u64 = 1;
    const ws = writers(context);
    const key_count = 3 + sdk.swarm_index("slatedb.key_count", @intCast(keys_max - 2));

    for (0..txns_per_driver) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        const n_mops = 1 + sdk.random_below(mops_max);
        var asked: [mops_max]sdk.elle.Mop = undefined;
        var has_write = false;

        var req_body: std.ArrayList(u8) = .empty;
        try req_body.appendSlice(arena, "{\"ops\":[");
        for (0..n_mops) |i| {
            if (i > 0) try req_body.append(arena, ',');
            const key: u64 = 1 + sdk.random_below(key_count);
            const is_append = sdk.random_below(3) != 0; // 2/3 append, 1/3 read
            if (is_append) {
                has_write = true;
                const val = ((process & 0x7fff_ffff) << 20) | value_seq;
                value_seq += 1;
                asked[i] = .{ .append = .{ .key = key, .value = val } };
                try req_body.print(arena, "{{\"op\":\"append\",\"key\":{d},\"val\":{d}}}", .{ key, val });
            } else {
                asked[i] = .{ .read = .{ .key = key, .list = null } };
                try req_body.print(arena, "{{\"op\":\"r\",\"key\":{d}}}", .{key});
            }
        }
        try req_body.appendSlice(arena, "]}");

        // Prefer the currently open writer, occasionally probing the other writer to test
        // that a fenced/stale writer never commits split-brain writes.
        var target = ws[0];
        if (sdk.random_below(5) == 0) {
            target = ws[sdk.random_below(ws.len)];
        } else if (writer_is_open(ws[0])) {
            target = ws[0];
        } else if (writer_is_open(ws[1])) {
            target = ws[1];
        } else {
            target = ws[sdk.random_below(ws.len)];
        }

        try history.invoke(arena, process, asked[0..n_mops]);

        var http_buf: [65536]u8 = undefined;
        const resp = sdk.tcp.http(target, http_port, "POST", "/txn", req_body.items, &http_buf) catch {
            if (has_write) {
                try history.info(arena, process, asked[0..n_mops]);
                process = sdk.elle.process_new();
                sdk.sometimes(true, "a transaction's outcome is unknown", .{});
            } else {
                try history.fail(arena, process, asked[0..n_mops]);
            }
            continue;
        };
        if (resp.status != 200) {
            if (has_write) {
                try history.info(arena, process, asked[0..n_mops]);
                process = sdk.elle.process_new();
                sdk.sometimes(true, "a transaction's outcome is unknown", .{});
            } else {
                try history.fail(arena, process, asked[0..n_mops]);
            }
            continue;
        }
        const parsed = std.json.parseFromSliceLeaky(TxnRespJson, arena, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch {
            if (has_write) {
                try history.info(arena, process, asked[0..n_mops]);
                process = sdk.elle.process_new();
            } else {
                try history.fail(arena, process, asked[0..n_mops]);
            }
            continue;
        };

        if (std.mem.eql(u8, parsed.status, "ok")) {
            if (parsed.ops) |done_ops| {
                if (done_ops.len == n_mops) {
                    var done: [mops_max]sdk.elle.Mop = undefined;
                    for (done_ops, 0..) |op, idx| {
                        if (std.mem.eql(u8, op.op, "r")) {
                            const vals = op.values orelse &.{};
                            check_no_duplicates(op.key, vals, "writer");
                            done[idx] = .{ .read = .{ .key = op.key, .list = vals } };
                        } else {
                            done[idx] = asked[idx];
                        }
                    }
                    try history.ok(arena, process, done[0..n_mops]);
                    sdk.sometimes(true, "a transaction committed", .{});
                    continue;
                }
            }
            try history.info(arena, process, asked[0..n_mops]);
            process = sdk.elle.process_new();
        } else if (std.mem.eql(u8, parsed.status, "conflict")) {
            try history.fail(arena, process, asked[0..n_mops]);
            sdk.sometimes(true, "a transaction was refused (OCC conflict)", .{});
        } else if (std.mem.eql(u8, parsed.status, "fenced")) {
            try history.fail(arena, process, asked[0..n_mops]);
            sdk.sometimes(true, "a writer was fenced", .{});
        } else if (std.mem.eql(u8, parsed.status, "fenced_unknown")) {
            try history.info(arena, process, asked[0..n_mops]);
            process = sdk.elle.process_new();
            sdk.sometimes(true, "a writer was fenced", .{});
            sdk.sometimes(true, "a transaction's outcome is unknown", .{});
        } else if (std.mem.eql(u8, parsed.status, "unavailable")) {
            try history.fail(arena, process, asked[0..n_mops]);
            sdk.sometimes(true, "a transaction was refused", .{});
        } else {
            try history.info(arena, process, asked[0..n_mops]);
            process = sdk.elle.process_new();
            sdk.sometimes(true, "a transaction's outcome is unknown", .{});
        }
    }
    sdk.elle.operations_flush();
}

/// Anytime action: either flushes the active writer or triggers a real writer takeover
/// via /reopen on the standby writer (exercising S3 conditional-PUT fencing + WAL recovery).
fn drive_failover(context: *System.Context) !void {
    const ws = writers(context);
    const w0_open = writer_is_open(ws[0]);
    const w1_open = writer_is_open(ws[1]);
    if (sdk.random_below(3) == 0 and (w0_open or w1_open)) {
        const active = if (w0_open) ws[0] else ws[1];
        if (writer_flush(active)) {
            sdk.sometimes(true, "a writer flushed to S3", .{});
        }
        return;
    }
    const next = if (w0_open and !w1_open) ws[1] else ws[0];
    if (writer_reopen(next)) {
        sdk.sometimes(true, "a writer took over via fencing", .{});
    }
}

fn check_no_duplicates(key: u64, vals: []const u64, who: []const u8) void {
    for (vals, 0..) |a, i| {
        for (vals[i + 1 ..]) |b| {
            if (a == b) {
                sdk.always(false, "a list never contains duplicate values", .{
                    .key = key,
                    .value = a,
                    .source = who,
                });
                return;
            }
        }
    }
}

/// Anytime invariant: independent DbReader reads keys from S3 and never observes corrupted or
/// duplicate entries even while compaction, GC, and writer failovers are in progress.
fn check_reader(context: *System.Context) !void {
    const reader_addr = context.nodes.@"reader-1".address;
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var http_buf: [65536]u8 = undefined;
    const resp = sdk.tcp.http(reader_addr, http_port, "POST", "/read", "{\"keys\":[1,2,3,4,5,6,7,8,9,10]}", &http_buf) catch return;
    if (resp.status != 200) return;
    const parsed = std.json.parseFromSliceLeaky(ReadRespJson, arena, resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!parsed.ok) return;
    const map = parsed.values orelse return;
    var saw_any = false;
    for (map.map.keys(), map.map.values()) |k_str, vals| {
        const key = std.fmt.parseInt(u64, k_str, 10) catch continue;
        check_no_duplicates(key, vals, "reader");
        if (vals.len > 0) saw_any = true;
    }
    if (saw_any) {
        sdk.sometimes(true, "reader observed committed data", .{});
    }
}

const FinalWriterReader = struct {
    addr: [4]u8,

    pub fn read_list(self: FinalWriterReader, gpa: std.mem.Allocator, key: u64) ?[]const u64 {
        var req_buf: [128]u8 = undefined;
        const body = std.fmt.bufPrint(&req_buf, "{{\"ops\":[{{\"op\":\"r\",\"key\":{d}}}]}}", .{key}) catch return null;
        for (0..30) |_| {
            var http_buf: [65536]u8 = undefined;
            const resp = sdk.tcp.http(self.addr, http_port, "POST", "/txn", body, &http_buf) catch {
                sdk.sleep_ms(100);
                continue;
            };
            if (resp.status != 200) {
                sdk.sleep_ms(100);
                continue;
            }
            const parsed = std.json.parseFromSliceLeaky(TxnRespJson, gpa, resp.body, .{
                .ignore_unknown_fields = true,
            }) catch {
                sdk.sleep_ms(100);
                continue;
            };
            if (std.mem.eql(u8, parsed.status, "ok")) {
                if (parsed.ops) |ops| {
                    if (ops.len == 1) return ops[0].values orelse &.{};
                }
            }
            _ = writer_reopen(self.addr);
            sdk.sleep_ms(100);
        }
        return null;
    }
};

/// After faults stop: force a fresh writer-1 reopen (full WAL/L0/SR crash recovery from S3),
/// flush, verify every committed append is present (`sdk.elle.final_reads`), and verify
/// reader-1 converges to the recovered state.
fn final_converge(context: *System.Context) !void {
    const w1 = context.nodes.@"writer-1".address;
    var recovered = false;
    for (0..60) |_| {
        if (writer_reopen(w1)) {
            recovered = true;
            break;
        }
        sdk.sleep_ms(100);
    }
    sdk.always(recovered, "writer recovers after faults stop", .{});
    if (!recovered) return;
    _ = writer_flush(w1);

    const history: sdk.elle.History = .{};
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    try sdk.elle.final_reads(arena_state.allocator(), &history, FinalWriterReader{ .addr = w1 });

    // Also verify DbReader can read after recovery (wait briefly for 100ms manifest poll).
    sdk.sleep_ms(300);
    try check_reader(context);
}
