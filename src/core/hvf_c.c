// SPDX-License-Identifier: MIT
// Native Apple Silicon Hypervisor.framework backend for determinismo's core VM.
// Compiled only on macOS (aarch64-macos); Linux x86_64 KVM builds never compile this file.
#include <Hypervisor/Hypervisor.h>
#include <arpa/inet.h>
#include <mach/mach.h>
#include <mach/vm_statistics.h>
#include <pthread.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/sysctl.h>
#include <sys/time.h>
#include <unistd.h>

#define HVF_RAM_BASE          0x40000000ULL
#define HVF_GIC_DIST_BASE     0x08000000ULL
#define HVF_PL011_BASE        0x09000000ULL
#define HVF_PL011_SIZE        0x00001000ULL
#define HVF_GIC_REDIST_BASE   0x0a000000ULL
#define HVF_VIRTIO_BASE       0x0d000000ULL
#define HVF_VIRTIO_STRIDE     0x00001000ULL

#define HVF_PL011_INTID       33U // SPI 1
#define HVF_TIMER_INTID       34U // SPI 2
#define HVF_ACTION_INTID      35U // SPI 3
#define HVF_VIRTIO_INTID_BASE 48U // SPI 16..41

// PSCI 0.2/1.0 SMC/HVC function IDs
#define PSCI_VERSION      0x84000000ULL
#define PSCI_CPU_OFF      0x84000002ULL
#define PSCI_SYSTEM_OFF   0x84000008ULL
#define PSCI_SYSTEM_RESET 0x84000009ULL
#define PSCI_FEATURES     0x8400000aULL
#define SMCCC_VERSION     0x80000000ULL

#define HVF_EXIT_HVC        1U
#define HVF_EXIT_MMIO       2U
#define HVF_EXIT_WFI        3U
#define HVF_EXIT_PSCI_OFF   4U
#define HVF_EXIT_PSCI_RESET 5U
#define HVF_EXIT_CANCELED   6U
#define HVF_EXIT_ERROR      7U
#define HVF_EXIT_HUNG       8U

// Fork-safe zero-overhead spin watchdog: detects un-preemptable guest tight loops
// (>15s inside a single hv_vcpu_run with zero exits) so workers never hang at 100% CPU.
static _Atomic uint64_t g_wd_exit_seq = 0;
static _Atomic int g_wd_in_run = 0;
static _Atomic int g_wd_fired = 0;
static _Atomic uint64_t g_wd_vcpu = 0;
static _Atomic int g_wd_stop = 0;
static pid_t g_wd_pid = 0;
static pthread_t g_wd_thread;
static pthread_mutex_t g_wd_mu = PTHREAD_MUTEX_INITIALIZER;
static pthread_cond_t g_wd_cv = PTHREAD_COND_INITIALIZER;

static void *hvf_wd_main(void *arg) {
    (void)arg;
    uint64_t last_seq = atomic_load_explicit(&g_wd_exit_seq, memory_order_relaxed);
    unsigned stuck_ticks = 0;
    pthread_mutex_lock(&g_wd_mu);
    while (!atomic_load_explicit(&g_wd_stop, memory_order_acquire)) {
        struct timeval tv;
        gettimeofday(&tv, NULL);
        struct timespec ts;
        ts.tv_sec = tv.tv_sec;
        ts.tv_nsec = (tv.tv_usec * 1000L) + 500000000L; // 500ms tick
        if (ts.tv_nsec >= 1000000000L) {
            ts.tv_sec += 1;
            ts.tv_nsec -= 1000000000L;
        }
        pthread_cond_timedwait(&g_wd_cv, &g_wd_mu, &ts);
        if (atomic_load_explicit(&g_wd_stop, memory_order_acquire)) break;
        int in_run = atomic_load_explicit(&g_wd_in_run, memory_order_acquire);
        uint64_t seq = atomic_load_explicit(&g_wd_exit_seq, memory_order_relaxed);
        if (in_run && seq == last_seq) {
            if (++stuck_ticks >= 30) { // 15s with zero exits
                hv_vcpu_t vcpu = (hv_vcpu_t)atomic_load_explicit(&g_wd_vcpu, memory_order_relaxed);
                atomic_store_explicit(&g_wd_fired, 1, memory_order_release);
                hv_vcpus_exit(&vcpu, 1);
                stuck_ticks = 0;
            }
        } else {
            last_seq = seq;
            stuck_ticks = 0;
        }
    }
    pthread_mutex_unlock(&g_wd_mu);
    return NULL;
}

static void hvf_wd_ensure(void) {
    pid_t me = getpid();
    if (g_wd_pid == me) return;
    // Fresh process (initial or post-fork): re-init sync primitives and spawn thread.
    pthread_mutex_init(&g_wd_mu, NULL);
    pthread_cond_init(&g_wd_cv, NULL);
    atomic_store_explicit(&g_wd_stop, 0, memory_order_relaxed);
    atomic_store_explicit(&g_wd_in_run, 0, memory_order_relaxed);
    atomic_store_explicit(&g_wd_fired, 0, memory_order_relaxed);
    if (pthread_create(&g_wd_thread, NULL, hvf_wd_main, NULL) == 0) {
        g_wd_pid = me;
    }
}

static void hvf_wd_shutdown(void) {
    if (g_wd_pid != getpid()) return;
    pthread_mutex_lock(&g_wd_mu);
    atomic_store_explicit(&g_wd_stop, 1, memory_order_release);
    pthread_cond_signal(&g_wd_cv);
    pthread_mutex_unlock(&g_wd_mu);
    pthread_join(g_wd_thread, NULL);
    g_wd_pid = 0;
}

#define HVF_GIC_STATE_MAX 262144U

static const hv_sys_reg_t kSavedSysRegs[] = {
    HV_SYS_REG_SP_EL0,
    HV_SYS_REG_SP_EL1,
    HV_SYS_REG_ELR_EL1,
    HV_SYS_REG_SPSR_EL1,
    HV_SYS_REG_CPACR_EL1,
    HV_SYS_REG_TTBR0_EL1,
    HV_SYS_REG_TTBR1_EL1,
    HV_SYS_REG_TCR_EL1,
    HV_SYS_REG_MAIR_EL1,
    HV_SYS_REG_VBAR_EL1,
    HV_SYS_REG_CONTEXTIDR_EL1,
    HV_SYS_REG_TPIDR_EL0,
    HV_SYS_REG_TPIDRRO_EL0,
    HV_SYS_REG_TPIDR_EL1,
    HV_SYS_REG_CNTKCTL_EL1,
    HV_SYS_REG_PAR_EL1,
    HV_SYS_REG_FAR_EL1,
    HV_SYS_REG_ESR_EL1,
    HV_SYS_REG_MDSCR_EL1,
    HV_SYS_REG_AMAIR_EL1,
    HV_SYS_REG_AFSR0_EL1,
    HV_SYS_REG_AFSR1_EL1,
    HV_SYS_REG_APIAKEYLO_EL1,
    HV_SYS_REG_APIAKEYHI_EL1,
    HV_SYS_REG_APIBKEYLO_EL1,
    HV_SYS_REG_APIBKEYHI_EL1,
    HV_SYS_REG_APDAKEYLO_EL1,
    HV_SYS_REG_APDAKEYHI_EL1,
    HV_SYS_REG_APDBKEYLO_EL1,
    HV_SYS_REG_APDBKEYHI_EL1,
    HV_SYS_REG_APGAKEYLO_EL1,
    HV_SYS_REG_APGAKEYHI_EL1,
    // Restore SCTLR_EL1 last so TTBR0/1, TCR, MAIR, VBAR, CPACR, and PAC keys are active first.
    HV_SYS_REG_SCTLR_EL1,
};
#define HVF_NUM_SYS_REGS 33U

static const hv_gic_icc_reg_t kSavedIccRegs[] = {
    HV_GIC_ICC_REG_SRE_EL1,
    HV_GIC_ICC_REG_PMR_EL1,
    HV_GIC_ICC_REG_BPR0_EL1,
    HV_GIC_ICC_REG_AP0R0_EL1,
    HV_GIC_ICC_REG_AP1R0_EL1,
    HV_GIC_ICC_REG_BPR1_EL1,
    HV_GIC_ICC_REG_CTLR_EL1,
    HV_GIC_ICC_REG_IGRPEN0_EL1,
    HV_GIC_ICC_REG_IGRPEN1_EL1,
};
#define HVF_NUM_ICC_REGS 9U

typedef struct {
    uint64_t vcpu;
    void *exit_info;
    void *ram;
    uint64_t ram_size;
    uint32_t active;
    uint32_t _pad;
} HvfVm;

typedef struct {
    uint32_t kind;
    uint32_t is_write;
    uint32_t len;
    uint32_t srt;
    uint32_t sse;
    uint32_t imm;
    uint64_t pc;
    uint64_t ipa;
    uint64_t val;
    uint64_t x0;
    uint64_t x1;
    uint64_t x2;
    uint64_t x3;
    uint64_t ec;
    uint64_t syndrome;
} HvfExit;

typedef struct {
    uint64_t gprs[31];
    uint64_t pc;
    uint64_t cpsr;
    uint64_t fpcr;
    uint64_t fpsr;
    uint64_t sys_regs[HVF_NUM_SYS_REGS];
    uint64_t icc_regs[HVF_NUM_ICC_REGS];
    uint8_t simd[32 * 16];
    uint32_t gic_size;
    uint32_t timer_armed;
    uint32_t timer_irq_pending;
    uint32_t action_irq_pending;
    uint64_t timer_deadline_ns;
    uint64_t vtime_ns;
    uint64_t branches;
    uint32_t pl011_cr;
    uint32_t pl011_imsc;
    uint32_t pl011_ris;
    uint32_t pl011_lcr_h;
    uint32_t pl011_ibrd;
    uint32_t pl011_fbrd;
    uint32_t pl011_ifls;
    uint32_t _pad;
    uint8_t gic_data[HVF_GIC_STATE_MAX];
} HvfSnapshotState;

// Minimal FDT v17 builder
#define FDT_MAGIC      0xd00dfeedU
#define FDT_BEGIN_NODE 1U
#define FDT_END_NODE   2U
#define FDT_PROP       3U
#define FDT_END        9U

typedef struct {
    uint8_t structs[65536];
    size_t slen;
    char strings[8192];
    size_t tlen;
} FdtBuf;

static void fdt_put_u32(FdtBuf *f, uint32_t v) {
    uint32_t be = htonl(v);
    memcpy(f->structs + f->slen, &be, 4);
    f->slen += 4;
}

static void fdt_align4(FdtBuf *f) {
    while (f->slen & 3) f->structs[f->slen++] = 0;
}

static uint32_t fdt_str_off(FdtBuf *f, const char *name) {
    size_t nlen = strlen(name) + 1;
    size_t off = 0;
    while (off < f->tlen) {
        size_t cur = strlen(f->strings + off) + 1;
        if (cur == nlen && memcmp(f->strings + off, name, nlen) == 0) return (uint32_t)off;
        off += cur;
    }
    uint32_t res = (uint32_t)f->tlen;
    memcpy(f->strings + f->tlen, name, nlen);
    f->tlen += nlen;
    return res;
}

static void fdt_begin_node(FdtBuf *f, const char *name) {
    fdt_put_u32(f, FDT_BEGIN_NODE);
    size_t nlen = strlen(name) + 1;
    memcpy(f->structs + f->slen, name, nlen);
    f->slen += nlen;
    fdt_align4(f);
}

static void fdt_end_node(FdtBuf *f) {
    fdt_put_u32(f, FDT_END_NODE);
}

static void fdt_prop_raw(FdtBuf *f, const char *name, const void *data, size_t len) {
    uint32_t soff = fdt_str_off(f, name);
    fdt_put_u32(f, FDT_PROP);
    fdt_put_u32(f, (uint32_t)len);
    fdt_put_u32(f, soff);
    if (len > 0) {
        memcpy(f->structs + f->slen, data, len);
        f->slen += len;
        fdt_align4(f);
    }
}

static void fdt_prop_str(FdtBuf *f, const char *name, const char *val) {
    fdt_prop_raw(f, name, val, strlen(val) + 1);
}

static void fdt_prop_u32(FdtBuf *f, const char *name, uint32_t val) {
    uint32_t be = htonl(val);
    fdt_prop_raw(f, name, &be, 4);
}

static void fdt_prop_u64(FdtBuf *f, const char *name, uint64_t val) {
    uint32_t be[2] = { htonl((uint32_t)(val >> 32)), htonl((uint32_t)(val & 0xffffffffULL)) };
    fdt_prop_raw(f, name, be, 8);
}

static void fdt_prop_u32s(FdtBuf *f, const char *name, const uint32_t *vals, size_t count) {
    uint32_t tmp[32];
    for (size_t i = 0; i < count; i++) tmp[i] = htonl(vals[i]);
    fdt_prop_raw(f, name, tmp, count * 4);
}

static size_t build_linux_dtb(uint8_t *out, size_t max_out, uint64_t ram_size,
                              uint64_t initrd_start, uint64_t initrd_end,
                              uint64_t gic_dist_size, uint64_t gic_redist_base,
                              uint64_t gic_redist_size, uint64_t mpidr,
                              uint32_t block_count,
                              const uint8_t rng_seed[64],
                              const char *bootargs) {
    FdtBuf *f = calloc(1, sizeof(FdtBuf));
    if (!f) return 0;

    const uint32_t PH_GIC = 1;
    const uint32_t PH_CLK = 2;

    fdt_begin_node(f, "");
    fdt_prop_str(f, "compatible", "linux,dummy-virt");
    fdt_prop_u32(f, "#address-cells", 2);
    fdt_prop_u32(f, "#size-cells", 2);
    fdt_prop_u32(f, "interrupt-parent", PH_GIC);

    // /chosen
    fdt_begin_node(f, "chosen");
    fdt_prop_str(f, "bootargs", bootargs);
    fdt_prop_str(f, "stdout-path", "/pl011@9000000");
    fdt_prop_raw(f, "rng-seed", rng_seed, 64);
    if (initrd_end > initrd_start) {
        fdt_prop_u64(f, "linux,initrd-start", initrd_start);
        fdt_prop_u64(f, "linux,initrd-end", initrd_end);
    }
    fdt_end_node(f);

    // /memory@40000000
    fdt_begin_node(f, "memory@40000000");
    fdt_prop_str(f, "device_type", "memory");
    uint32_t mem_reg[4] = {
        (uint32_t)(HVF_RAM_BASE >> 32), (uint32_t)HVF_RAM_BASE,
        (uint32_t)(ram_size >> 32),     (uint32_t)ram_size,
    };
    fdt_prop_u32s(f, "reg", mem_reg, 4);
    fdt_end_node(f);

    // /cpus
    fdt_begin_node(f, "cpus");
    fdt_prop_u32(f, "#address-cells", 1);
    fdt_prop_u32(f, "#size-cells", 0);
    fdt_begin_node(f, "cpu@0");
    fdt_prop_str(f, "device_type", "cpu");
    fdt_prop_str(f, "compatible", "arm,arm-v8");
    fdt_prop_u32(f, "reg", (uint32_t)(mpidr & 0xffffffULL));
    fdt_prop_str(f, "enable-method", "psci");
    fdt_end_node(f);
    fdt_end_node(f);

    // /psci
    fdt_begin_node(f, "psci");
    const char psci_compat[] = "arm,psci-1.0\0arm,psci-0.2";
    fdt_prop_raw(f, "compatible", psci_compat, sizeof(psci_compat));
    fdt_prop_str(f, "method", "hvc");
    fdt_end_node(f);

    // /intc@8000000 (GICv3)
    fdt_begin_node(f, "intc@8000000");
    fdt_prop_str(f, "compatible", "arm,gic-v3");
    fdt_prop_raw(f, "interrupt-controller", NULL, 0);
    fdt_prop_u32(f, "#interrupt-cells", 3);
    fdt_prop_u32(f, "#address-cells", 2);
    fdt_prop_u32(f, "#size-cells", 2);
    fdt_prop_u32(f, "phandle", PH_GIC);
    uint32_t gic_reg[8] = {
        (uint32_t)(HVF_GIC_DIST_BASE >> 32), (uint32_t)HVF_GIC_DIST_BASE,
        (uint32_t)(gic_dist_size >> 32),     (uint32_t)gic_dist_size,
        (uint32_t)(gic_redist_base >> 32),   (uint32_t)gic_redist_base,
        (uint32_t)(gic_redist_size >> 32),   (uint32_t)gic_redist_size,
    };
    fdt_prop_u32s(f, "reg", gic_reg, 8);
    fdt_end_node(f);

    // /det-timer: SPI 2 (INTID 34, timer) + SPI 3 (INTID 35, action IRQ)
    fdt_begin_node(f, "det-timer");
    fdt_prop_str(f, "compatible", "determinismo,hvf-timer");
    uint32_t det_irqs[6] = { 0, 2, 4, 0, 3, 4 };
    fdt_prop_u32s(f, "interrupts", det_irqs, 6);
    fdt_end_node(f);

    // /timer (required by arm64 time_init(), overridden by det_clock/det_timer)
    fdt_begin_node(f, "timer");
    fdt_prop_str(f, "compatible", "arm,armv8-timer");
    uint32_t timer_irqs[12] = {
        1, 13, 0x104,
        1, 14, 0x104,
        1, 11, 0x104,
        1, 10, 0x104,
    };
    fdt_prop_u32s(f, "interrupts", timer_irqs, 12);
    fdt_prop_raw(f, "always-on", NULL, 0);
    fdt_end_node(f);

    // /apb-pclk
    fdt_begin_node(f, "apb-pclk");
    fdt_prop_str(f, "compatible", "fixed-clock");
    fdt_prop_u32(f, "#clock-cells", 0);
    fdt_prop_u32(f, "clock-frequency", 24000000);
    fdt_prop_str(f, "clock-output-names", "clk24mhz");
    fdt_prop_u32(f, "phandle", PH_CLK);
    fdt_end_node(f);

    // /pl011@9000000
    fdt_begin_node(f, "pl011@9000000");
    const char pl011_compat[] = "arm,pl011\0arm,primecell";
    fdt_prop_raw(f, "compatible", pl011_compat, sizeof(pl011_compat));
    uint32_t pl011_reg[4] = { 0, (uint32_t)HVF_PL011_BASE, 0, (uint32_t)HVF_PL011_SIZE };
    fdt_prop_u32s(f, "reg", pl011_reg, 4);
    uint32_t pl011_irq[3] = { 0, 1, 4 };
    fdt_prop_u32s(f, "interrupts", pl011_irq, 3);
    uint32_t pl011_clks[2] = { PH_CLK, PH_CLK };
    fdt_prop_u32s(f, "clocks", pl011_clks, 2);
    const char pl011_clk_names[] = "uartclk\0apb_pclk";
    fdt_prop_raw(f, "clock-names", pl011_clk_names, sizeof(pl011_clk_names));
    fdt_end_node(f);

    // /virtio_mmio@d000000 + i * 0x1000 (one per attached EROFS disk)
    // Emit in reverse order so Linux probes index 0 as /dev/vda, 1 as /dev/vdb, etc., OR forward?
    // Linux OF platform populates children in FDT order -> /dev/vda = index 0!
    for (uint32_t i = 0; i < block_count && i < 26; i++) {
        uint64_t addr = HVF_VIRTIO_BASE + (uint64_t)i * HVF_VIRTIO_STRIDE;
        char name[64];
        snprintf(name, sizeof(name), "virtio_mmio@%llx", (unsigned long long)addr);
        fdt_begin_node(f, name);
        fdt_prop_str(f, "compatible", "virtio,mmio");
        uint32_t vreg[4] = {
            (uint32_t)(addr >> 32), (uint32_t)addr,
            0, (uint32_t)HVF_VIRTIO_STRIDE,
        };
        fdt_prop_u32s(f, "reg", vreg, 4);
        uint32_t virq[3] = { 0, 16U + i, 4 }; // GIC_SPI (16+i), level-high
        fdt_prop_u32s(f, "interrupts", virq, 3);
        fdt_prop_raw(f, "dma-coherent", NULL, 0);
        fdt_end_node(f);
    }

    fdt_end_node(f); // root
    fdt_put_u32(f, FDT_END);

    uint32_t hdr_size = 40;
    uint32_t off_mem_rsvmap = hdr_size;
    uint32_t off_dt_struct = off_mem_rsvmap + 16;
    uint32_t off_dt_strings = off_dt_struct + (uint32_t)f->slen;
    uint32_t totalsize = off_dt_strings + (uint32_t)f->tlen;
    totalsize = (totalsize + 7U) & ~7U;
    if (totalsize > max_out) {
        free(f);
        return 0;
    }

    memset(out, 0, totalsize);
    uint32_t hdr[10] = {
        htonl(FDT_MAGIC),
        htonl(totalsize),
        htonl(off_dt_struct),
        htonl(off_dt_strings),
        htonl(off_mem_rsvmap),
        htonl(17),
        htonl(16),
        htonl(0),
        htonl((uint32_t)f->tlen),
        htonl((uint32_t)f->slen),
    };
    memcpy(out, hdr, 40);
    memcpy(out + off_dt_struct, f->structs, f->slen);
    memcpy(out + off_dt_strings, f->strings, f->tlen);
    free(f);
    return totalsize;
}

int hvf_vm_init(void *ram, uint64_t ram_size, HvfVm *out) {
    memset(out, 0, sizeof(*out));
    hv_return_t r = hv_vm_create(NULL);
    if (r != HV_SUCCESS) return (int)r;

    hv_gic_config_t gcfg = hv_gic_config_create();
    hv_gic_config_set_distributor_base(gcfg, HVF_GIC_DIST_BASE);
    hv_gic_config_set_redistributor_base(gcfg, HVF_GIC_REDIST_BASE);
    r = hv_gic_create(gcfg);
    if (r != HV_SUCCESS) {
        hv_vm_destroy();
        return (int)r;
    }

    r = hv_vm_map(ram, HVF_RAM_BASE, (size_t)ram_size,
                  HV_MEMORY_READ | HV_MEMORY_WRITE | HV_MEMORY_EXEC);
    if (r != HV_SUCCESS) {
        hv_vm_destroy();
        return (int)r;
    }

    hv_vcpu_config_t vcfg = hv_vcpu_config_create();
    hv_vcpu_t vcpu = 0;
    hv_vcpu_exit_t *exit_info = NULL;
    r = hv_vcpu_create(&vcpu, &exit_info, vcfg);
    os_release(vcfg);
    if (r != HV_SUCCESS) {
        hv_vm_unmap(HVF_RAM_BASE, (size_t)ram_size);
        hv_vm_destroy();
        return (int)r;
    }

    // Activate this vCPU's GICv3 redistributor immediately (MPIDR Aff0=0, RES1 bit 31).
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL);
    hv_vcpu_set_vtimer_mask(vcpu, true);

    out->vcpu = (uint64_t)vcpu;
    out->exit_info = (void *)exit_info;
    out->ram = ram;
    out->ram_size = ram_size;
    out->active = 1;
    return 0;
}

void hvf_vm_deinit(HvfVm *h) {
    if (!h || !h->active) return;
    hvf_wd_shutdown();
    hv_vcpu_destroy((hv_vcpu_t)h->vcpu);
    hv_vm_unmap(HVF_RAM_BASE, (size_t)h->ram_size);
    hv_vm_destroy();
    h->active = 0;
    h->vcpu = 0;
    h->exit_info = NULL;
}

int hvf_boot_linux(HvfVm *h,
                   const uint8_t *kernel, uint64_t klen,
                   const uint8_t *initrd, uint64_t ilen,
                   const char *cmdline, uint32_t block_count,
                   const uint8_t rng_seed[64]) {
    if (!h || !h->active) return -1;
    uint8_t *ram = (uint8_t *)h->ram;
    uint64_t ram_size = h->ram_size;
    hv_vcpu_t vcpu = (hv_vcpu_t)h->vcpu;

    // Zero architectural state for 100% deterministic cold boot.
    for (int i = 0; i < 31; i++) hv_vcpu_set_reg(vcpu, (hv_reg_t)(HV_REG_X0 + i), 0);
    for (size_t i = 0; i < HVF_NUM_SYS_REGS; i++) hv_vcpu_set_sys_reg(vcpu, kSavedSysRegs[i], 0);
    hv_simd_fp_uchar16_t zero_q = {0};
    for (int i = 0; i < 32; i++) hv_vcpu_set_simd_fp_reg(vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + i), zero_q);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, 0x80000000ULL);

    uint64_t k_off = 0x200000ULL; // 2 MiB aligned
    if (k_off + klen >= ram_size) return -2;
    memcpy(ram + k_off, kernel, (size_t)klen);
    // Neutralize hardware RNDR/RNDRRS, vDSO CNTVCT/CNTVCTSS, and add_interrupt_randomness()
    // in the loaded kernel image so neither EL1 nor vDSO pulls host silicon entropy, host
    // wall counter, or GICv3 IRQ PC skid into Linux's CRNG (which is already deterministically
    // seeded from the DTB rng-seed via random.trust_bootloader=on).
    // - RNDR/RNDRRS -> `ands xT, xzr, xzr` (0xea1f03e0 | rt): xT=0, Z=1 (RNDR unavailable).
    // - CNTVCT/CNTVCTSS -> `orr xT, xzr, xzr` (0xaa1f03e0 | rt): xT=0.
    // - add_interrupt_randomness() (identifiable by DET_HC_CLOCK hvc #0x4445 followed within
    //   16 insns by `ldr x*, [x*, #256]` reading pt_regs->pc) -> `ret` (0xd65f03c0).
    {
        uint32_t *insns = (uint32_t *)(ram + k_off);
        size_t n_insns = (size_t)(klen / 4);
        for (size_t i = 0; i < n_insns; i++) {
            uint32_t w = insns[i];
            uint32_t op = w & 0xffffffe0U;
            if (op == 0xd53b2400U || op == 0xd53b2420U) {
                insns[i] = 0xea1f03e0U | (w & 0x1fU);
            } else if (op == 0xd53be040U || op == 0xd53be0c0U) {
                insns[i] = 0xaa1f03e0U | (w & 0x1fU);
            } else if (w == 0xd40888a2U && i >= 7 && i + 16 < n_insns) {
                // Check if this hvc #0x4445 is inside add_interrupt_randomness():
                // `ldr x*, [x*, #256]` has encoding (insn & 0xfffffc00) == 0xf9408000.
                for (size_t j = 1; j <= 16; j++) {
                    if ((insns[i + j] & 0xfffffc00U) == 0xf9408000U) {
                        // Backtrack to function prologue `stp x29, x30, [sp, #-N]!`
                        for (size_t k = 1; k <= 12 && k <= i; k++) {
                            if ((insns[i - k] & 0xffc07fffU) == 0xa9807bfdU) {
                                insns[i - k] = 0xd65f03c0U; // ret
                                break;
                            }
                        }
                        break;
                    }
                }
            }
        }
    }

    uint64_t initrd_start = 0, initrd_end = 0;
    if (initrd && ilen > 0) {
        // Place initrd at 64 MiB offset (or after kernel aligned to 2 MiB if larger)
        uint64_t i_off = 0x04000000ULL;
        uint64_t after_k = (k_off + klen + 0x1fffffULL) & ~0x1fffffULL;
        if (after_k > i_off) i_off = after_k;
        if (i_off + ilen >= ram_size - 0x00400000ULL) return -3;
        memcpy(ram + i_off, initrd, (size_t)ilen);
        initrd_start = HVF_RAM_BASE + i_off;
        initrd_end = initrd_start + ilen;
    }

    size_t gic_dist_size = 0x10000;
    size_t gic_redist_size = 0x20000;
    hv_ipa_t gic_redist_base = HVF_GIC_REDIST_BASE;
    uint64_t mpidr = 0;
    hv_gic_get_distributor_size(&gic_dist_size);
    hv_gic_get_redistributor_size(&gic_redist_size);
    hv_gic_get_redistributor_base(vcpu, &gic_redist_base);
    hv_vcpu_get_sys_reg(vcpu, HV_SYS_REG_MPIDR_EL1, &mpidr);

    uint64_t dtb_off = ram_size - 0x200000ULL;
    size_t dtb_len = build_linux_dtb(ram + dtb_off, 0x100000ULL,
                                     ram_size, initrd_start, initrd_end,
                                     gic_dist_size, gic_redist_base, gic_redist_size,
                                     mpidr, block_count, rng_seed, cmdline);
    if (dtb_len == 0) return -4;

    hv_vcpu_set_reg(vcpu, HV_REG_PC, HVF_RAM_BASE + k_off);
    hv_vcpu_set_reg(vcpu, HV_REG_X0, HVF_RAM_BASE + dtb_off);
    hv_vcpu_set_reg(vcpu, HV_REG_CPSR, 0x3c5ULL); // EL1h, DAIF masked
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_SCTLR_EL1, 0x30c50838ULL); // MMU off, LE
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CPACR_EL1, 3ULL << 20);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CNTKCTL_EL1, 0);
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CNTV_CTL_EL0, 2);
    hv_vcpu_set_vtimer_mask(vcpu, true);
    return 0;
}

int hvf_run(HvfVm *h, HvfExit *out) {
    hv_vcpu_t vcpu = (hv_vcpu_t)h->vcpu;
    hv_vcpu_exit_t *ex = (hv_vcpu_exit_t *)h->exit_info;
    hvf_wd_ensure();
    atomic_store_explicit(&g_wd_vcpu, (uint64_t)vcpu, memory_order_relaxed);

    while (true) {
        atomic_store_explicit(&g_wd_fired, 0, memory_order_relaxed);
        atomic_store_explicit(&g_wd_in_run, 1, memory_order_release);
        hv_return_t r = hv_vcpu_run(vcpu);
        atomic_store_explicit(&g_wd_in_run, 0, memory_order_release);
        atomic_fetch_add_explicit(&g_wd_exit_seq, 1, memory_order_relaxed);
        if (r != HV_SUCCESS) {
            memset(out, 0, sizeof(*out));
            out->kind = HVF_EXIT_ERROR;
            out->syndrome = (uint64_t)r;
            return -1;
        }
        if (ex->reason == HV_EXIT_REASON_VTIMER_ACTIVATED) {
            hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CNTV_CTL_EL0, 2);
            hv_vcpu_set_vtimer_mask(vcpu, true);
            continue;
        }
        if (ex->reason == HV_EXIT_REASON_CANCELED) {
            memset(out, 0, sizeof(*out));
            if (atomic_exchange_explicit(&g_wd_fired, 0, memory_order_acq_rel) != 0) {
                uint64_t pc = 0, cpsr = 0;
                hv_vcpu_get_reg(vcpu, HV_REG_PC, &pc);
                hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &cpsr);
                fprintf(stderr, "[hvf] guest un-preemptable spin (>15s without exit) pc=0x%llx el=%llu\n",
                        (unsigned long long)pc, (unsigned long long)((cpsr >> 2) & 3ULL));
                out->kind = HVF_EXIT_HUNG;
                out->pc = pc;
                return 0;
            }
            out->kind = HVF_EXIT_CANCELED;
            return 0;
        }
        if (ex->reason != HV_EXIT_REASON_EXCEPTION) {
            memset(out, 0, sizeof(*out));
            out->kind = HVF_EXIT_ERROR;
            out->syndrome = (uint64_t)ex->reason;
            return -1;
        }

        uint64_t syn = ex->exception.syndrome;
        uint64_t ec = (syn >> 26) & 0x3fULL;
        uint64_t pc = 0;
        hv_vcpu_get_reg(vcpu, HV_REG_PC, &pc);

        if (ec == 0x18) { // Trapped MSR/MRS -> return 0
            bool is_read = (syn & 1) != 0;
            uint32_t rt = (uint32_t)((syn >> 5) & 0x1f);
            if (is_read && rt != 31) hv_vcpu_set_reg(vcpu, (hv_reg_t)(HV_REG_X0 + rt), 0);
            hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4);
            continue;
        }

        if (ec == 0x16) { // HVC64 (PC already past instruction)
            uint32_t imm = (uint32_t)(syn & 0xffffU);
            uint64_t x0 = 0, x1 = 0, x2 = 0, x3 = 0;
            hv_vcpu_get_reg(vcpu, HV_REG_X0, &x0);
            hv_vcpu_get_reg(vcpu, HV_REG_X1, &x1);
            hv_vcpu_get_reg(vcpu, HV_REG_X2, &x2);
            hv_vcpu_get_reg(vcpu, HV_REG_X3, &x3);

            if (imm == 0) {
                switch (x0) {
                    case SMCCC_VERSION:
                        hv_vcpu_set_reg(vcpu, HV_REG_X0, 0x00010001ULL);
                        continue;
                    case PSCI_VERSION:
                        hv_vcpu_set_reg(vcpu, HV_REG_X0, 0x00010000ULL);
                        continue;
                    case PSCI_FEATURES:
                        if (x1 == PSCI_VERSION || x1 == PSCI_SYSTEM_OFF ||
                            x1 == PSCI_SYSTEM_RESET || x1 == PSCI_CPU_OFF) {
                            hv_vcpu_set_reg(vcpu, HV_REG_X0, 0);
                        } else {
                            hv_vcpu_set_reg(vcpu, HV_REG_X0, (uint64_t)-1LL);
                        }
                        continue;
                    case PSCI_SYSTEM_OFF:
                    case PSCI_CPU_OFF:
                        memset(out, 0, sizeof(*out));
                        out->kind = HVF_EXIT_PSCI_OFF;
                        return 0;
                    case PSCI_SYSTEM_RESET:
                        memset(out, 0, sizeof(*out));
                        out->kind = HVF_EXIT_PSCI_RESET;
                        return 0;
                    default:
                        hv_vcpu_set_reg(vcpu, HV_REG_X0, (uint64_t)-1LL);
                        continue;
                }
            }
            memset(out, 0, sizeof(*out));
            out->kind = HVF_EXIT_HVC;
            out->imm = imm;
            out->pc = pc;
            out->x0 = x0;
            out->x1 = x1;
            out->x2 = x2;
            out->x3 = x3;
            return 0;
        }

        if (ec == 0x01) { // WFI / WFE
            hv_vcpu_set_reg(vcpu, HV_REG_PC, pc + 4);
            memset(out, 0, sizeof(*out));
            out->kind = HVF_EXIT_WFI;
            out->pc = pc;
            return 0;
        }

        if (ec == 0x24) { // Data Abort (MMIO)
            bool isv = ((syn >> 24) & 1) != 0;
            if (!isv) {
                memset(out, 0, sizeof(*out));
                out->kind = HVF_EXIT_ERROR;
                out->ec = ec;
                out->syndrome = syn;
                out->pc = pc;
                out->ipa = ex->exception.physical_address;
                return -1;
            }
            uint32_t sas = (uint32_t)((syn >> 22) & 0x3);
            uint32_t sse = (uint32_t)((syn >> 21) & 0x1);
            uint32_t srt = (uint32_t)((syn >> 16) & 0x1f);
            uint32_t is_write = (uint32_t)((syn >> 6) & 0x1);
            uint64_t val = 0;
            if (is_write && srt != 31) {
                hv_vcpu_get_reg(vcpu, (hv_reg_t)(HV_REG_X0 + srt), &val);
            }
            memset(out, 0, sizeof(*out));
            out->kind = HVF_EXIT_MMIO;
            out->is_write = is_write;
            out->len = 1U << sas;
            out->srt = srt;
            out->sse = sse;
            out->pc = pc;
            out->ipa = ex->exception.physical_address;
            out->val = val;
            return 0;
        }

        memset(out, 0, sizeof(*out));
        out->kind = HVF_EXIT_ERROR;
        out->ec = ec;
        out->syndrome = syn;
        out->pc = pc;
        out->ipa = ex->exception.physical_address;
        return -1;
    }
}

void hvf_set_hvc_ret0(HvfVm *h, uint64_t x0) {
    hv_vcpu_t vcpu = (hv_vcpu_t)h->vcpu;
    hv_vcpu_set_reg(vcpu, HV_REG_X0, x0);
}

void hvf_set_hvc_ret(HvfVm *h, uint64_t x0, uint64_t x1, uint64_t x2) {
    hv_vcpu_t vcpu = (hv_vcpu_t)h->vcpu;
    hv_vcpu_set_reg(vcpu, HV_REG_X0, x0);
    hv_vcpu_set_reg(vcpu, HV_REG_X1, x1);
    hv_vcpu_set_reg(vcpu, HV_REG_X2, x2);
}

void hvf_mmio_complete(HvfVm *h, const HvfExit *ex, uint64_t read_val) {
    hv_vcpu_t vcpu = (hv_vcpu_t)h->vcpu;
    if (!ex->is_write && ex->srt != 31) {
        uint64_t v = read_val;
        if (ex->sse) {
            if (ex->len == 1) v = (uint64_t)(int64_t)(int8_t)v;
            else if (ex->len == 2) v = (uint64_t)(int64_t)(int16_t)v;
            else if (ex->len == 4) v = (uint64_t)(int64_t)(int32_t)v;
        }
        hv_vcpu_set_reg(vcpu, (hv_reg_t)(HV_REG_X0 + ex->srt), v);
    }
    hv_vcpu_set_reg(vcpu, HV_REG_PC, ex->pc + 4);
}

void hvf_set_spi(uint32_t intid, uint32_t level) {
    hv_gic_set_spi(intid, level != 0);
}

int hvf_save_state(HvfVm *h, HvfSnapshotState *out) {
    if (!h || !h->active) return -1;
    hv_vcpu_t vcpu = (hv_vcpu_t)h->vcpu;

    for (int i = 0; i < 31; i++) {
        hv_vcpu_get_reg(vcpu, (hv_reg_t)(HV_REG_X0 + i), &out->gprs[i]);
    }
    hv_vcpu_get_reg(vcpu, HV_REG_PC, &out->pc);
    hv_vcpu_get_reg(vcpu, HV_REG_CPSR, &out->cpsr);
    hv_vcpu_get_reg(vcpu, HV_REG_FPCR, &out->fpcr);
    hv_vcpu_get_reg(vcpu, HV_REG_FPSR, &out->fpsr);
    for (size_t i = 0; i < HVF_NUM_SYS_REGS; i++) {
        hv_vcpu_get_sys_reg(vcpu, kSavedSysRegs[i], &out->sys_regs[i]);
    }
    for (size_t i = 0; i < HVF_NUM_ICC_REGS; i++) {
        hv_gic_get_icc_reg(vcpu, kSavedIccRegs[i], &out->icc_regs[i]);
    }
    for (int i = 0; i < 32; i++) {
        hv_simd_fp_uchar16_t q;
        hv_vcpu_get_simd_fp_reg(vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + i), &q);
        memcpy(out->simd + i * 16, &q, 16);
    }

    out->gic_size = 0;
    hv_gic_state_t gs = hv_gic_state_create();
    if (gs) {
        size_t sz = 0;
        hv_gic_state_get_size(gs, &sz);
        if (sz > HVF_GIC_STATE_MAX) {
            os_release(gs);
            return -2;
        }
        hv_gic_state_get_data(gs, out->gic_data);
        out->gic_size = (uint32_t)sz;
        os_release(gs);
    }
    return 0;
}

int hvf_restore_state(HvfVm *h, const HvfSnapshotState *in) {
    if (!h || !h->active) return -1;
    hv_vcpu_t vcpu = (hv_vcpu_t)h->vcpu;

    for (int i = 0; i < 31; i++) {
        hv_vcpu_set_reg(vcpu, (hv_reg_t)(HV_REG_X0 + i), in->gprs[i]);
    }
    hv_vcpu_set_reg(vcpu, HV_REG_PC, in->pc);
    hv_vcpu_set_reg(vcpu, HV_REG_CPSR, in->cpsr);
    hv_vcpu_set_reg(vcpu, HV_REG_FPCR, in->fpcr);
    hv_vcpu_set_reg(vcpu, HV_REG_FPSR, in->fpsr);
    for (size_t i = 0; i < HVF_NUM_SYS_REGS; i++) {
        hv_vcpu_set_sys_reg(vcpu, kSavedSysRegs[i], in->sys_regs[i]);
    }
    for (int i = 0; i < 32; i++) {
        hv_simd_fp_uchar16_t q;
        memcpy(&q, in->simd + i * 16, 16);
        hv_vcpu_set_simd_fp_reg(vcpu, (hv_simd_fp_reg_t)(HV_SIMD_FP_REG_Q0 + i), q);
    }
    if (in->gic_size > 0 && in->gic_size <= HVF_GIC_STATE_MAX) {
        hv_return_t gr = hv_gic_set_state(in->gic_data, (size_t)in->gic_size);
        if (gr != HV_SUCCESS) return (int)gr;
    }
    for (size_t i = 0; i < HVF_NUM_ICC_REGS; i++) {
        hv_gic_set_icc_reg(vcpu, kSavedIccRegs[i], in->icc_regs[i]);
    }
    hv_vcpu_set_sys_reg(vcpu, HV_SYS_REG_CNTV_CTL_EL0, 2);
    hv_vcpu_set_vtimer_mask(vcpu, true);
    return 0;
}

// Host memory stats for src/cpus.zig on macOS (kind: 0 = MemTotal, 1 = MemAvailable).
uint64_t darwin_meminfo_bytes(int kind) {
    uint64_t total = 0;
    size_t sz = sizeof(total);
    if (sysctlbyname("hw.memsize", &total, &sz, NULL, 0) != 0) total = 16ULL << 30;
    if (kind == 0) return total;

    vm_size_t page_size = 16384;
    host_page_size(mach_host_self(), &page_size);
    vm_statistics64_data_t vmstat;
    mach_msg_type_number_t count = HOST_VM_INFO64_COUNT;
    if (host_statistics64(mach_host_self(), HOST_VM_INFO64,
                          (host_info64_t)&vmstat, &count) != KERN_SUCCESS) {
        return total / 2;
    }
    uint64_t avail_pages = (uint64_t)vmstat.free_count +
                           (uint64_t)vmstat.inactive_count +
                           (uint64_t)vmstat.speculative_count +
                           (uint64_t)vmstat.purgeable_count;
    uint64_t avail = avail_pages * (uint64_t)page_size;
    return avail > total ? total : avail;
}
