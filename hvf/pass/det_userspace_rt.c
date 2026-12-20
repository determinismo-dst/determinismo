// SPDX-License-Identifier: MIT
// Userspace Linux runtime for LLVM backward-branch counter pass (det_branch_pass.dylib).
// Links into any ARM64 Linux binary (e.g. redis-server, redisraft.so) to report consumed
// backward branches to /dev/determinismo -> HVC #0x4445 in determinismo-hvf.
#include <fcntl.h>
#include <stdint.h>
#include <sys/ioctl.h>
#include <unistd.h>

#define DET_IOCTL_QUANTUM 0x4401U

int64_t __det_budget = 50000;
static int64_t __det_quantum_size = 50000;
static int __det_fd = -2;

static inline void __det_ensure_fd(void) {
    if (__det_fd == -2) {
        __det_fd = open("/dev/determinismo", O_RDWR | O_CLOEXEC);
    }
}

__attribute__((noinline, cold))
void __det_quantum_trap(void) {
    int64_t diff = __det_quantum_size - __det_budget;
    uint64_t consumed = diff > 0 ? (uint64_t)diff : 0;
    __det_ensure_fd();
    if (__det_fd >= 0) {
        long next_q = ioctl(__det_fd, DET_IOCTL_QUANTUM, (unsigned long)consumed);
        if (next_q > 0) {
            __det_quantum_size = (int64_t)next_q;
            __det_budget = (int64_t)next_q;
            return;
        }
    }
    __det_budget = __det_quantum_size;
}
