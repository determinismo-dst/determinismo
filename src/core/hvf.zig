// SPDX-License-Identifier: MIT
//! Zig interface to Apple Silicon Hypervisor.framework (`src/core/hvf_c.c`).
//! On Linux, all functions are compile-time unreachable stubs so Linux builds stay zero-diff.
const std = @import("std");
const builtin = @import("builtin");

pub const enabled = builtin.os.tag == .macos;

pub const ram_base: u64 = 0x4000_0000;
pub const pl011_base: u64 = 0x0900_0000;
pub const pl011_size: u64 = 0x0000_1000;
pub const virtio_base: u64 = 0x0d00_0000;
pub const virtio_stride: u64 = 0x0000_1000;

pub const pl011_intid: u32 = 33;
pub const timer_intid: u32 = 34;
pub const action_intid: u32 = 35;
pub const virtio_intid_base: u32 = 48;

pub const det_hvc_imm: u32 = 0x4445;

pub const hc_quantum: u64 = 1;
pub const hc_emit: u64 = 2;
pub const hc_random: u64 = 3;
pub const hc_clock: u64 = 4;
pub const hc_sleep: u64 = 5;
pub const hc_puts: u64 = 6;
pub const hc_exit: u64 = 7;
pub const hc_set_timer: u64 = 8;
pub const hc_ack_timer: u64 = 9;
pub const hc_idle: u64 = 10;
pub const hc_doorbell: u64 = 11;
pub const hc_ack_action: u64 = 12;

pub const exit_hvc: u32 = 1;
pub const exit_mmio: u32 = 2;
pub const exit_wfi: u32 = 3;
pub const exit_psci_off: u32 = 4;
pub const exit_psci_reset: u32 = 5;
pub const exit_canceled: u32 = 6;
pub const exit_error: u32 = 7;
pub const exit_hung: u32 = 8;

pub const gic_state_max = 262144;
pub const num_sys_regs = 33;
pub const num_icc_regs = 9;

pub const VmHandle = extern struct {
    vcpu: u64 = 0,
    exit_info: ?*anyopaque = null,
    ram: ?*anyopaque = null,
    ram_size: u64 = 0,
    active: u32 = 0,
    _pad: u32 = 0,
};

pub const Exit = extern struct {
    kind: u32 = 0,
    is_write: u32 = 0,
    len: u32 = 0,
    srt: u32 = 0,
    sse: u32 = 0,
    imm: u32 = 0,
    pc: u64 = 0,
    ipa: u64 = 0,
    val: u64 = 0,
    x0: u64 = 0,
    x1: u64 = 0,
    x2: u64 = 0,
    x3: u64 = 0,
    ec: u64 = 0,
    syndrome: u64 = 0,
};

pub const SnapshotState = extern struct {
    gprs: [31]u64 = @splat(0),
    pc: u64 = 0,
    cpsr: u64 = 0,
    fpcr: u64 = 0,
    fpsr: u64 = 0,
    sys_regs: [num_sys_regs]u64 = @splat(0),
    icc_regs: [num_icc_regs]u64 = @splat(0),
    simd: [32 * 16]u8 = @splat(0),
    gic_size: u32 = 0,
    timer_armed: u32 = 0,
    timer_irq_pending: u32 = 0,
    action_irq_pending: u32 = 0,
    timer_deadline_ns: u64 = 0,
    vtime_ns: u64 = 0,
    branches: u64 = 0,
    pl011_cr: u32 = 0,
    pl011_imsc: u32 = 0,
    pl011_ris: u32 = 0,
    pl011_lcr_h: u32 = 0,
    pl011_ibrd: u32 = 0,
    pl011_fbrd: u32 = 0,
    pl011_ifls: u32 = 0,
    _pad: u32 = 0,
    gic_data: [gic_state_max]u8 = @splat(0),
};

pub const Pl011 = struct {
    cr: u32 = 0,
    imsc: u32 = 0,
    ris: u32 = 0,
    lcr_h: u32 = 0,
    ibrd: u32 = 0,
    fbrd: u32 = 0,
    ifls: u32 = 0,

    pub fn updateIrq(p: *const Pl011) void {
        setSpi(pl011_intid, (p.ris & p.imsc) != 0);
    }
};

const c_api = if (enabled) struct {
    extern "c" fn hvf_vm_init(ram: *anyopaque, ram_size: u64, out: *VmHandle) c_int;
    extern "c" fn hvf_vm_deinit(h: *VmHandle) void;
    extern "c" fn hvf_boot_linux(
        h: *VmHandle,
        kernel: [*]const u8,
        klen: u64,
        initrd: ?[*]const u8,
        ilen: u64,
        cmdline: [*:0]const u8,
        block_count: u32,
        rng_seed: *const [64]u8,
    ) c_int;
    extern "c" fn hvf_run(h: *VmHandle, out: *Exit) c_int;
    extern "c" fn hvf_set_hvc_ret0(h: *VmHandle, x0: u64) void;
    extern "c" fn hvf_set_hvc_ret(h: *VmHandle, x0: u64, x1: u64, x2: u64) void;
    extern "c" fn hvf_mmio_complete(h: *VmHandle, ex: *const Exit, read_val: u64) void;
    extern "c" fn hvf_set_spi(intid: u32, level: u32) void;
    extern "c" fn hvf_save_state(h: *VmHandle, out: *SnapshotState) c_int;
    extern "c" fn hvf_restore_state(h: *VmHandle, in: *const SnapshotState) c_int;
} else struct {};

pub fn vmInit(ram: []u8, out: *VmHandle) !void {
    if (!enabled) unreachable;
    if (c_api.hvf_vm_init(ram.ptr, ram.len, out) != 0) return error.HvfInitFailed;
}

pub fn vmDeinit(h: *VmHandle) void {
    if (!enabled) return;
    c_api.hvf_vm_deinit(h);
}

pub fn bootLinux(
    h: *VmHandle,
    kernel: []const u8,
    initrd: ?[]const u8,
    cmdline: [:0]const u8,
    block_count: u32,
    rng_seed: *const [64]u8,
) !void {
    if (!enabled) unreachable;
    const rc = c_api.hvf_boot_linux(
        h,
        kernel.ptr,
        kernel.len,
        if (initrd) |i| i.ptr else null,
        if (initrd) |i| i.len else 0,
        cmdline.ptr,
        block_count,
        rng_seed,
    );
    if (rc != 0) return error.HvfBootFailed;
}

pub fn run(h: *VmHandle, out: *Exit) !void {
    if (!enabled) unreachable;
    if (c_api.hvf_run(h, out) != 0) return error.HvfRunFailed;
}

pub fn setHvcRet0(h: *VmHandle, x0: u64) void {
    if (!enabled) unreachable;
    c_api.hvf_set_hvc_ret0(h, x0);
}

pub fn setHvcRet(h: *VmHandle, x0: u64, x1: u64, x2: u64) void {
    if (!enabled) unreachable;
    c_api.hvf_set_hvc_ret(h, x0, x1, x2);
}

pub fn mmioComplete(h: *VmHandle, ex: *const Exit, read_val: u64) void {
    if (!enabled) unreachable;
    c_api.hvf_mmio_complete(h, ex, read_val);
}

pub fn setSpi(intid: u32, high: bool) void {
    if (!enabled) return;
    c_api.hvf_set_spi(intid, if (high) 1 else 0);
}

pub fn saveState(h: *VmHandle, out: *SnapshotState) !void {
    if (!enabled) unreachable;
    if (c_api.hvf_save_state(h, out) != 0) return error.HvfSaveFailed;
}

pub fn restoreState(h: *VmHandle, in: *const SnapshotState) !void {
    if (!enabled) unreachable;
    if (c_api.hvf_restore_state(h, in) != 0) return error.HvfRestoreFailed;
}
