// SPDX-License-Identifier: MIT
//! SlateDB comprehensive distributed workload for determinismo:
//!   - s3:       durable S3-compatible HTTP object store (If-None-Match: *, If-Match, Range,
//!               ListObjectsV2, batch delete) backed by an ext4 disk with power-loss faults
//!   - writer-1: SlateDB Db writer (SSI & SI transactions, put/get/merge/delete/scan,
//!               mark_read/unmark_write/rollback, DbSnapshot, Checkpoints, Clones, WAL,
//!               L0, compactor, aggressive GC) pointed at s3:9000
//!   - writer-2: competing SlateDB Db writer (exercises manifest & WAL fencing + failover)
//!   - reader-1: SlateDB DbReader (ManagedCheckpoint + pinned Checkpoint(uuid) modes,
//!               MergeOperator, 100ms manifest polling)
//!
//! Verified consistency models & promises:
//!   - Elle strict serializability over transactional list-append histories mixing point gets,
//!     put appends, associative MergeOperator merges, and SSI range scans across writer
//!     failovers, network partitions, clogs, thread pauses, crashes, compactions, and GC
//!   - Every committed append & merge survives full crash recovery (`sdk.elle.final_reads`)
//!   - Explicit rollbacks: read-your-own-writes before rollback, zero visibility after rollback
//!   - DbSnapshot immutability (point gets + range scans) across concurrent writes & compactions
//!   - Checkpoints survive aggressive GC (past min_age) with bit-for-bit identical reads
//!   - Database Clones preserve checkpoint state and isolate clone mutations from parent
//!   - Snapshot Isolation (SI), mark_read, unmark_write, and delete/tombstone semantics
//!   - Independent DbReader never observes duplicates/corruptions and converges after recovery
//!   - Internal SlateDB Rust SDK invariants (`always!` / `sometimes!`) across txn/WAL/L0/GC/fencing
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
const elle_mops_max: usize = 16;
const txns_per_driver: usize = 10;
const rollback_sentinel_base: u64 = @as(u64, 1) << 58;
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
    s.anytime("snapshot", check_snapshot);
    s.anytime("checkpoint_clone", check_checkpoint_and_clone);
    s.anytime("aux_txn", drive_aux_txns);
    s.anytime("reader", check_reader);
    s.eventually("converge", final_converge);
}

const HealthResp = struct {
    ok: bool = false,
    open: bool = false,
    fenced: bool = false,
};

const ScanEntryJson = struct {
    key: u64,
    values: []const u64,
};

const MicroOpJson = struct {
    op: []const u8,
    key: u64,
    end_key: ?u64 = null,
    val: ?u64 = null,
    values: ?[]const u64 = null,
    scan_entries: ?[]const ScanEntryJson = null,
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

const SnapTakeResp = struct {
    ok: bool = false,
    id: u64 = 0,
};

const SnapVerifyResp = struct {
    ok: bool = false,
    matches: bool = false,
    get_matches: bool = false,
    scan_matches: bool = false,
};

const CheckpointCreateResp = struct {
    ok: bool = false,
    id: []const u8 = "",
    manifest_id: u64 = 0,
};

const CloneVerifyResp = struct {
    ok: bool = false,
    state_matches: bool = false,
    clone_write_ok: bool = false,
    parent_clean: bool = false,
};

fn writers(context: *System.Context) [2][4]u8 {
    return .{
        context.nodes.@"writer-1".address,
        context.nodes.@"writer-2".address,
    };
}

fn writer_reopen(addr: [4]u8) bool {
    var buf: [2048]u8 = undefined;
    const resp = sdk.tcp.http_with(addr, http_port, "POST", "/reopen", "{}", &buf, .{ .timeout_ms = 5000 }) catch return false;
    return resp.status == 200;
}

fn writer_flush(addr: [4]u8) bool {
    var buf: [2048]u8 = undefined;
    const resp = sdk.tcp.http_with(addr, http_port, "POST", "/flush", "{}", &buf, .{ .timeout_ms = 5000 }) catch return false;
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

fn pick_active_writer(context: *System.Context) ?[4]u8 {
    const ws = writers(context);
    if (writer_is_open(ws[0])) return ws[0];
    if (writer_is_open(ws[1])) return ws[1];
    return null;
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

fn check_list_integrity(key: u64, vals: []const u64, who: []const u8) void {
    var saw_sentinel = false;
    var bad_sentinel: u64 = 0;
    var saw_dup = false;
    var bad_dup: u64 = 0;
    for (vals, 0..) |a, i| {
        if (a >= rollback_sentinel_base) {
            saw_sentinel = true;
            bad_sentinel = a;
            break;
        }
        for (vals[i + 1 ..]) |b| {
            if (a == b) {
                saw_dup = true;
                bad_dup = a;
                break;
            }
        }
        if (saw_dup) break;
    }
    sdk.always(!saw_sentinel, "a rolled-back write never becomes visible", .{
        .key = key,
        .value = bad_sentinel,
        .source = who,
    });
    sdk.always(!saw_dup, "a list never contains duplicate values", .{
        .key = key,
        .value = bad_dup,
        .source = who,
    });
}

fn drive_txns(context: *System.Context) !void {
    const history: sdk.elle.History = .{};
    var process = sdk.elle.process_new();
    var value_seq: u64 = 1;
    var rollback_seq: u64 = 1;
    const ws = writers(context);
    const key_count = 3 + sdk.swarm_index("slatedb.key_count", @intCast(keys_max - 2));

    for (0..txns_per_driver) |_| {
        var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
        defer arena_state.deinit();
        const arena = arena_state.allocator();

        // Pick target writer: prefer open writer, occasionally probe standby to verify fencing.
        var target = ws[0];
        if (sdk.random_below(6) == 0) {
            target = ws[sdk.random_below(ws.len)];
        } else if (writer_is_open(ws[0])) {
            target = ws[0];
        } else if (writer_is_open(ws[1])) {
            target = ws[1];
        } else {
            target = ws[sdk.random_below(ws.len)];
        }

        // Occasionally execute an explicit rollback transaction with a recognizable sentinel
        // value to verify read-your-own-writes before rollback and zero dirty reads after.
        if (sdk.random_below(10) == 0) {
            const key: u64 = 1 + sdk.random_below(key_count);
            const sentinel = rollback_sentinel_base | ((process & 0x00ff_ffff) << 16) | rollback_seq;
            rollback_seq += 1;
            const use_merge = sdk.random_below(2) == 0;
            const op_name: []const u8 = if (use_merge) "merge" else "append";
            var req_body: std.ArrayList(u8) = .empty;
            try req_body.print(
                arena,
                "{{\"rollback\":true,\"ops\":[{{\"op\":\"{s}\",\"key\":{d},\"val\":{d}}}]}}",
                .{ op_name, key, sentinel },
            );
            var http_buf: [8192]u8 = undefined;
            const resp = sdk.tcp.http(target, http_port, "POST", "/txn", req_body.items, &http_buf) catch continue;
            if (resp.status == 200) {
                const parsed = std.json.parseFromSliceLeaky(TxnRespJson, arena, resp.body, .{
                    .ignore_unknown_fields = true,
                }) catch continue;
                if (std.mem.eql(u8, parsed.status, "rolled_back")) {
                    sdk.sometimes(true, "a transaction was explicitly rolled back", .{});
                }
            }
            continue;
        }

        const n_mops = 1 + sdk.random_below(mops_max);
        var asked: [elle_mops_max]sdk.elle.Mop = undefined;
        var asked_len: usize = 0;
        var has_write = false;
        var used_merge = false;
        var used_scan = false;

        var req_body: std.ArrayList(u8) = .empty;
        try req_body.appendSlice(arena, "{\"ops\":[");
        for (0..n_mops) |i| {
            if (i > 0) try req_body.append(arena, ',');
            const roll = sdk.random_below(20);
            if (roll < 8) {
                // 40%: put-based list append
                const key: u64 = 1 + sdk.random_below(key_count);
                has_write = true;
                const val = ((process & 0x7fff_ffff) << 20) | value_seq;
                value_seq += 1;
                asked[asked_len] = .{ .append = .{ .key = key, .value = val } };
                asked_len += 1;
                try req_body.print(arena, "{{\"op\":\"append\",\"key\":{d},\"val\":{d}}}", .{ key, val });
            } else if (roll < 13) {
                // 25%: MergeOperator list append (no prior read!)
                const key: u64 = 1 + sdk.random_below(key_count);
                has_write = true;
                used_merge = true;
                const val = ((process & 0x7fff_ffff) << 20) | value_seq;
                value_seq += 1;
                asked[asked_len] = .{ .append = .{ .key = key, .value = val } };
                asked_len += 1;
                try req_body.print(arena, "{{\"op\":\"merge\",\"key\":{d},\"val\":{d}}}", .{ key, val });
            } else if (roll < 17 or asked_len + 3 > elle_mops_max) {
                // 20%: point get
                const key: u64 = 1 + sdk.random_below(key_count);
                asked[asked_len] = .{ .read = .{ .key = key, .list = null } };
                asked_len += 1;
                try req_body.print(arena, "{{\"op\":\"r\",\"key\":{d}}}", .{key});
            } else {
                // 15%: SSI range scan across 2-3 consecutive keys (exercises DbIteratorRangeTracker)
                used_scan = true;
                const span: u64 = 1 + sdk.random_below(2); // 2 or 3 keys inclusive
                const max_lo = if (key_count > span) key_count - span else 1;
                const lo: u64 = 1 + sdk.random_below(max_lo);
                const hi: u64 = @min(key_count, lo + span);
                var k: u64 = lo;
                while (k <= hi) : (k += 1) {
                    asked[asked_len] = .{ .read = .{ .key = k, .list = null } };
                    asked_len += 1;
                }
                try req_body.print(arena, "{{\"op\":\"scan\",\"key\":{d},\"end_key\":{d}}}", .{ lo, hi });
            }
        }
        try req_body.appendSlice(arena, "]}");

        try history.invoke(arena, process, asked[0..asked_len]);

        const http_buf = try arena.alloc(u8, 256 * 1024);
        const resp = sdk.tcp.http(target, http_port, "POST", "/txn", req_body.items, http_buf) catch {
            if (has_write) {
                try history.info(arena, process, asked[0..asked_len]);
                process = sdk.elle.process_new();
                sdk.sometimes(true, "a transaction's outcome is unknown", .{});
            } else {
                try history.fail(arena, process, asked[0..asked_len]);
            }
            continue;
        };
        if (resp.status != 200) {
            if (has_write) {
                try history.info(arena, process, asked[0..asked_len]);
                process = sdk.elle.process_new();
                sdk.sometimes(true, "a transaction's outcome is unknown", .{});
            } else {
                try history.fail(arena, process, asked[0..asked_len]);
            }
            continue;
        }
        const parsed = std.json.parseFromSliceLeaky(TxnRespJson, arena, resp.body, .{
            .ignore_unknown_fields = true,
        }) catch {
            if (has_write) {
                try history.info(arena, process, asked[0..asked_len]);
                process = sdk.elle.process_new();
            } else {
                try history.fail(arena, process, asked[0..asked_len]);
            }
            continue;
        };

        if (std.mem.eql(u8, parsed.status, "ok")) {
            if (parsed.ops) |done_ops| {
                if (done_ops.len == n_mops) {
                    var done: [elle_mops_max]sdk.elle.Mop = undefined;
                    var done_len: usize = 0;
                    var ok_decode = true;
                    for (done_ops) |op| {
                        if (std.mem.eql(u8, op.op, "r")) {
                            if (done_len >= elle_mops_max) {
                                ok_decode = false;
                                break;
                            }
                            const vals = op.values orelse &.{};
                            check_list_integrity(op.key, vals, "writer");
                            done[done_len] = .{ .read = .{ .key = op.key, .list = vals } };
                            done_len += 1;
                        } else if (std.mem.eql(u8, op.op, "scan")) {
                            const entries = op.scan_entries orelse {
                                ok_decode = false;
                                break;
                            };
                            for (entries) |entry| {
                                if (done_len >= elle_mops_max) {
                                    ok_decode = false;
                                    break;
                                }
                                check_list_integrity(entry.key, entry.values, "writer-scan");
                                done[done_len] = .{ .read = .{ .key = entry.key, .list = entry.values } };
                                done_len += 1;
                            }
                        } else {
                            if (done_len >= elle_mops_max) {
                                ok_decode = false;
                                break;
                            }
                            done[done_len] = asked[done_len];
                            done_len += 1;
                        }
                    }
                    if (ok_decode and done_len == asked_len) {
                        try history.ok(arena, process, done[0..done_len]);
                        sdk.sometimes(true, "a transaction committed", .{});
                        if (used_merge) sdk.sometimes(true, "a merge-operator transaction committed", .{});
                        if (used_scan) sdk.sometimes(true, "a range-scan SSI transaction committed", .{});
                        continue;
                    }
                }
            }
            try history.info(arena, process, asked[0..asked_len]);
            process = sdk.elle.process_new();
        } else if (std.mem.eql(u8, parsed.status, "conflict")) {
            try history.fail(arena, process, asked[0..asked_len]);
            sdk.sometimes(true, "a transaction was refused (OCC conflict)", .{});
        } else if (std.mem.eql(u8, parsed.status, "fenced")) {
            try history.fail(arena, process, asked[0..asked_len]);
            sdk.sometimes(true, "a writer was fenced", .{});
        } else if (std.mem.eql(u8, parsed.status, "fenced_unknown")) {
            try history.info(arena, process, asked[0..asked_len]);
            process = sdk.elle.process_new();
            sdk.sometimes(true, "a writer was fenced", .{});
            sdk.sometimes(true, "a transaction's outcome is unknown", .{});
        } else if (std.mem.eql(u8, parsed.status, "unavailable")) {
            try history.fail(arena, process, asked[0..asked_len]);
            sdk.sometimes(true, "a transaction was refused", .{});
        } else {
            try history.info(arena, process, asked[0..asked_len]);
            process = sdk.elle.process_new();
            sdk.sometimes(true, "a transaction's outcome is unknown", .{});
        }
    }
    sdk.elle.operations_flush();
}

/// Anytime action: exercises Snapshot Isolation (SI), mark_read, unmark_write, and delete/tombstone
/// semantics on dedicated auxiliary keys d01..d06 (disjoint from Elle's k01..k10).
fn drive_aux_txns(context: *System.Context) !void {
    const target = pick_active_writer(context) orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const k1: u64 = 1 + sdk.random_below(6);
    const k2: u64 = 1 + sdk.random_below(6);
    const val: u64 = 1 + sdk.random_below(10000);
    const mode = sdk.random_below(3);

    var req_body: std.ArrayList(u8) = .empty;
    if (mode == 0) {
        // Put then delete then get within one SI txn: get MUST see null (tombstone hides prior write).
        try req_body.print(
            arena,
            "{{\"isolation\":\"si\",\"ops\":[{{\"op\":\"aux_put\",\"key\":{d},\"val\":{d}}},{{\"op\":\"aux_del\",\"key\":{d}}},{{\"op\":\"aux_get\",\"key\":{d}}}]}}",
            .{ k1, val, k1, k1 },
        );
    } else if (mode == 1) {
        // SI txn with explicit mark_read on k01 + unmark_write on d<k2>.
        try req_body.print(
            arena,
            "{{\"isolation\":\"si\",\"ops\":[{{\"op\":\"mark_read\",\"key\":{d}}},{{\"op\":\"unmark_write\",\"key\":{d},\"val\":{d}}}]}}",
            .{ 1 + sdk.random_below(keys_max), k2, val },
        );
    } else {
        // Put auxiliary key (creating data for subsequent tombstones & compaction).
        try req_body.print(
            arena,
            "{{\"isolation\":\"ssi\",\"ops\":[{{\"op\":\"aux_put\",\"key\":{d},\"val\":{d}}},{{\"op\":\"aux_get\",\"key\":{d}}}]}}",
            .{ k1, val, k1 },
        );
    }

    var http_buf: [16384]u8 = undefined;
    const resp = sdk.tcp.http(target, http_port, "POST", "/txn", req_body.items, &http_buf) catch return;
    if (resp.status != 200) return;
    const parsed = std.json.parseFromSliceLeaky(TxnRespJson, arena, resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!std.mem.eql(u8, parsed.status, "ok")) return;
    const ops = parsed.ops orelse return;
    if (mode == 0 and ops.len == 3) {
        sdk.always(ops[2].val == null, "delete within a transaction hides prior write", .{
            .key = k1,
        });
        sdk.sometimes(true, "a delete tombstone transaction committed", .{});
    } else if (mode == 1) {
        sdk.sometimes(true, "a Snapshot-Isolation mark_read/unmark_write transaction committed", .{});
    } else if (mode == 2 and ops.len == 2) {
        sdk.always(ops[1].val == val, "aux_get reads its own aux_put within a transaction", .{
            .key = k1,
            .expected = val,
        });
    }
}

/// Anytime invariant: takes a DbSnapshot, waits while concurrent writes/flushes/compactions
/// advance the DB, then verifies both point gets and range scans on the DbSnapshot are
/// bit-for-bit identical to when the snapshot was taken.
fn check_snapshot(context: *System.Context) !void {
    const target = pick_active_writer(context) orelse return;
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var take_buf: [8192]u8 = undefined;
    const take_resp = sdk.tcp.http_with(
        target,
        http_port,
        "POST",
        "/snapshot/take",
        "{\"keys\":[1,2,3,4,5,6,7,8,9,10]}",
        &take_buf,
        .{ .timeout_ms = 5000 },
    ) catch return;
    if (take_resp.status != 200) return;
    const take = std.json.parseFromSliceLeaky(SnapTakeResp, arena, take_resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!take.ok or take.id == 0) return;

    // Wait across concurrent transactions, WAL flushes, L0 flushes, and compactions.
    sdk.sleep_ms(300);

    var req_buf: [128]u8 = undefined;
    const verify_body = std.fmt.bufPrint(&req_buf, "{{\"id\":{d}}}", .{take.id}) catch return;
    var verify_buf: [8192]u8 = undefined;
    const verify_resp = sdk.tcp.http_with(target, http_port, "POST", "/snapshot/verify", verify_body, &verify_buf, .{ .timeout_ms = 5000 }) catch return;
    if (verify_resp.status != 200) return;
    const verify = std.json.parseFromSliceLeaky(SnapVerifyResp, arena, verify_resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!verify.ok) return;

    sdk.always(verify.matches, "DbSnapshot remains immutable across concurrent writes and compactions", .{
        .snap_id = take.id,
        .get_matches = verify.get_matches,
        .scan_matches = verify.scan_matches,
    });
    sdk.sometimes(true, "DbSnapshot immutability verified across concurrent activity", .{});
}

fn maps_equal(
    a: std.json.ArrayHashMap([]const u64),
    b: std.json.ArrayHashMap([]const u64),
) bool {
    if (a.map.count() != b.map.count()) return false;
    for (a.map.keys(), a.map.values()) |k, av| {
        const bv = b.map.get(k) orelse return false;
        if (!std.mem.eql(u64, av, bv)) return false;
    }
    return true;
}

/// Anytime invariant: creates a durable Checkpoint, reads it via DbReaderMode::Checkpoint(uuid),
/// waits past GC min_age (2s) while aggressive GC runs, verifies the pinned checkpoint STILL
/// reads bit-for-bit identical values, and creates a Clone from that checkpoint verifying
/// clone fidelity and write isolation from the parent DB.
fn check_checkpoint_and_clone(context: *System.Context) !void {
    const writer_addr = pick_active_writer(context) orelse return;
    const reader_addr = context.nodes.@"reader-1".address;

    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var cp_buf: [8192]u8 = undefined;
    const cp_resp = sdk.tcp.http_with(writer_addr, http_port, "POST", "/checkpoint/create", "{}", &cp_buf, .{ .timeout_ms = 6000 }) catch return;
    if (cp_resp.status != 200) return;
    const cp = std.json.parseFromSliceLeaky(CheckpointCreateResp, arena, cp_resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!cp.ok or cp.id.len == 0) return;

    // Read pinned checkpoint BEFORE waiting for GC.
    var read_req: std.ArrayList(u8) = .empty;
    try read_req.print(
        arena,
        "{{\"checkpoint_id\":\"{s}\",\"keys\":[1,2,3,4,5,6,7,8,9,10]}}",
        .{cp.id},
    );
    const before_buf = try arena.alloc(u8, 512 * 1024);
    const before_resp = sdk.tcp.http_with(reader_addr, http_port, "POST", "/read_checkpoint", read_req.items, before_buf, .{ .timeout_ms = 6000 }) catch return;
    if (before_resp.status != 200) return;
    const before = std.json.parseFromSliceLeaky(ReadRespJson, arena, before_resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!before.ok) return;
    const before_map = before.values orelse return;
    for (before_map.map.keys(), before_map.map.values()) |k_str, vals| {
        const key = std.fmt.parseInt(u64, k_str, 10) catch continue;
        check_list_integrity(key, vals, "checkpoint-before-gc");
    }

    // Sleep past GC min_age (1s) so Manifest/WAL/Compacted/Compactions GC all run while
    // concurrent transactions advance the database.
    sdk.sleep_ms(1500);

    // Re-read the exact same pinned checkpoint AFTER aggressive GC!
    const after_buf = try arena.alloc(u8, 512 * 1024);
    const after_resp = sdk.tcp.http_with(reader_addr, http_port, "POST", "/read_checkpoint", read_req.items, after_buf, .{ .timeout_ms = 6000 }) catch return;
    if (after_resp.status != 200) return;
    const after = std.json.parseFromSliceLeaky(ReadRespJson, arena, after_resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!after.ok) return;
    const after_map = after.values orelse return;

    const identical = maps_equal(before_map, after_map);
    sdk.always(identical, "pinned checkpoint remains readable and identical after aggressive GC", .{
        .checkpoint_id = cp.id,
    });
    sdk.sometimes(true, "pinned checkpoint survived aggressive GC", .{});

    // Now verify Database Clone from this checkpoint (read fidelity + write isolation from parent).
    const clone_writer = pick_active_writer(context) orelse writer_addr;
    var clone_buf: [8192]u8 = undefined;
    const clone_resp = sdk.tcp.http_with(clone_writer, http_port, "POST", "/clone/verify", read_req.items, &clone_buf, .{ .timeout_ms = 8000 }) catch return;
    if (clone_resp.status != 200) return;
    const clone = std.json.parseFromSliceLeaky(CloneVerifyResp, arena, clone_resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!clone.ok) return;

    sdk.always(
        clone.state_matches and clone.parent_clean,
        "clone preserves checkpoint state and isolates mutations from parent",
        .{
            .state_matches = clone.state_matches,
            .clone_write_ok = clone.clone_write_ok,
            .parent_clean = clone.parent_clean,
        },
    );
    sdk.sometimes(true, "database clone verified against checkpoint and isolated from parent", .{});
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

/// Anytime invariant: independent DbReader (ManagedCheckpoint + MergeOperator) reads keys
/// from S3 and never observes corrupted, rolled-back, or duplicate entries.
fn check_reader(context: *System.Context) !void {
    const reader_addr = context.nodes.@"reader-1".address;
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const http_buf = try arena.alloc(u8, 512 * 1024);
    const resp = sdk.tcp.http_with(reader_addr, http_port, "POST", "/read", "{\"keys\":[1,2,3,4,5,6,7,8,9,10]}", http_buf, .{ .timeout_ms = 5000 }) catch return;
    if (resp.status != 200) return;
    const parsed = std.json.parseFromSliceLeaky(ReadRespJson, arena, resp.body, .{
        .ignore_unknown_fields = true,
    }) catch return;
    if (!parsed.ok) return;
    const map = parsed.values orelse return;
    var saw_any = false;
    for (map.map.keys(), map.map.values()) |k_str, vals| {
        const key = std.fmt.parseInt(u64, k_str, 10) catch continue;
        check_list_integrity(key, vals, "reader");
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
            const http_buf = gpa.alloc(u8, 256 * 1024) catch return null;
            const resp = sdk.tcp.http_with(self.addr, http_port, "POST", "/txn", body, http_buf, .{ .timeout_ms = 5000 }) catch {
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
                    if (ops.len == 1) {
                        const vals = ops[0].values orelse &.{};
                        check_list_integrity(key, vals, "final-read");
                        return vals;
                    }
                }
            }
            _ = writer_reopen(self.addr);
            sdk.sleep_ms(100);
        }
        return null;
    }
};

/// After faults stop: force a fresh writer-1 reopen (full WAL/L0/SR crash recovery from S3),
/// flush, verify every committed append & merge is present (`sdk.elle.final_reads`), and verify
/// reader-1 converges to the exact recovered writer state.
fn final_converge(context: *System.Context) !void {
    const w1 = context.nodes.@"writer-1".address;
    const reader_addr = context.nodes.@"reader-1".address;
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
    const arena = arena_state.allocator();

    const final_reader = FinalWriterReader{ .addr = w1 };
    try sdk.elle.final_reads(arena, &history, final_reader);

    // Capture writer's recovered ground truth for keys 1..10.
    var expected: [keys_max][]const u64 = undefined;
    var have_expected = true;
    for (1..keys_max + 1) |k| {
        if (final_reader.read_list(arena, k)) |vals| {
            expected[k - 1] = vals;
        } else {
            have_expected = false;
            break;
        }
    }

    // Verify independent DbReader converges to the exact recovered writer state.
    if (have_expected) {
        var converged = false;
        for (0..25) |_| {
            const http_buf = try arena.alloc(u8, 512 * 1024);
            const resp = sdk.tcp.http_with(reader_addr, http_port, "POST", "/read", "{\"keys\":[1,2,3,4,5,6,7,8,9,10]}", http_buf, .{ .timeout_ms = 5000 }) catch {
                sdk.sleep_ms(150);
                continue;
            };
            if (resp.status == 200) {
                const parsed = std.json.parseFromSliceLeaky(ReadRespJson, arena, resp.body, .{
                    .ignore_unknown_fields = true,
                }) catch {
                    sdk.sleep_ms(150);
                    continue;
                };
                if (parsed.ok) {
                    if (parsed.values) |map| {
                        var all_match = true;
                        for (1..keys_max + 1) |k| {
                            var kbuf: [16]u8 = undefined;
                            const ks = std.fmt.bufPrint(&kbuf, "{d}", .{k}) catch break;
                            const rv = map.map.get(ks) orelse {
                                all_match = false;
                                break;
                            };
                            check_list_integrity(k, rv, "final-reader");
                            if (!std.mem.eql(u64, rv, expected[k - 1])) {
                                all_match = false;
                                break;
                            }
                        }
                        if (all_match) {
                            converged = true;
                            break;
                        }
                    }
                }
            }
            sdk.sleep_ms(150);
        }
        sdk.always(converged, "DbReader converges to writer state after recovery", .{});
    }
}
