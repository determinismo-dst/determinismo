/* SPDX-License-Identifier: GPL-2.0-only */
#ifndef __ASM_TIMEX_H
#define __ASM_TIMEX_H

#include <asm/arch_timer.h>

/* Deterministic virtual cycle counter for Apple Silicon HVF (no host CNTVCT_EL0 leakage). */
static inline unsigned long det_hvf_get_cycles(void)
{
	register u64 x0 asm("x0") = 4ULL; /* DET_HC_CLOCK */
	register u64 x1 asm("x1") = 0;
	register u64 x2 asm("x2") = 0;
	register u64 x3 asm("x3") = 0;

	asm volatile("hvc #0x4445"
		     : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3)
		     :
		     : "memory");
	return (unsigned long)x0;
}

#define get_cycles()	det_hvf_get_cycles()

#include <asm-generic/timex.h>

#endif
