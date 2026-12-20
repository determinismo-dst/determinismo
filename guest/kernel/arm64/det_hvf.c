// SPDX-License-Identifier: MIT
// Deterministic early clocksource, sched_clock, clockevent (SPI 2), and action IRQ (SPI 3)
// for Apple Silicon Hypervisor.framework (determinismo).
#include <linux/clockchips.h>
#include <linux/clocksource.h>
#include <linux/init.h>
#include <linux/interrupt.h>
#include <linux/of.h>
#include <linux/of_irq.h>
#include <linux/sched_clock.h>

#define DET_HC_CLOCK     4ULL
#define DET_HC_SET_TIMER 8ULL
#define DET_HC_ACK_TIMER 9ULL

int det_hvf_action_irq;
EXPORT_SYMBOL_GPL(det_hvf_action_irq);

static inline u64 det_hvf_hvc(u64 op, u64 a1, u64 a2, u64 a3)
{
	register u64 x0 asm("x0") = op;
	register u64 x1 asm("x1") = a1;
	register u64 x2 asm("x2") = a2;
	register u64 x3 asm("x3") = a3;

	asm volatile("hvc #0x4445"
		     : "+r"(x0), "+r"(x1), "+r"(x2), "+r"(x3)
		     :
		     : "memory");
	return x0;
}

static u64 notrace det_sched_clock_read(void)
{
	return det_hvf_hvc(DET_HC_CLOCK, 0, 0, 0);
}

static u64 det_clock_read(struct clocksource *cs)
{
	return det_hvf_hvc(DET_HC_CLOCK, 0, 0, 0);
}

static struct clocksource det_clocksource = {
	.name   = "det_clock",
	.rating = 500,
	.read   = det_clock_read,
	.mask   = CLOCKSOURCE_MASK(64),
	.flags  = CLOCK_SOURCE_IS_CONTINUOUS | CLOCK_SOURCE_VALID_FOR_HRES,
};

static int det_timer_set_next_event(unsigned long delta,
				    struct clock_event_device *evt)
{
	det_hvf_hvc(DET_HC_SET_TIMER, (u64)delta, 0, 0);
	return 0;
}

static int det_timer_shutdown(struct clock_event_device *evt)
{
	det_hvf_hvc(DET_HC_SET_TIMER, 0, 0, 0);
	return 0;
}

static struct clock_event_device det_clockevent = {
	.name                      = "det_timer",
	.rating                    = 500,
	.features                  = CLOCK_EVT_FEAT_ONESHOT,
	.set_next_event            = det_timer_set_next_event,
	.set_state_shutdown        = det_timer_shutdown,
	.set_state_oneshot_stopped = det_timer_shutdown,
};

static irqreturn_t det_timer_irq(int irq, void *dev_id)
{
	struct clock_event_device *evt = dev_id;

	det_hvf_hvc(DET_HC_ACK_TIMER, 0, 0, 0);
	if (evt->event_handler)
		evt->event_handler(evt);
	return IRQ_HANDLED;
}

static int __init det_hvf_timer_init(struct device_node *np)
{
	int irq, ret;

	sched_clock_register(det_sched_clock_read, 64, 1000000000UL);
	clocksource_register_hz(&det_clocksource, 1000000000U);

	irq = irq_of_parse_and_map(np, 0);
	if (irq <= 0) {
		pr_err("det_hvf: failed to map timer IRQ\n");
		return -ENODEV;
	}
	det_hvf_action_irq = irq_of_parse_and_map(np, 1);
	if (det_hvf_action_irq <= 0)
		pr_warn("det_hvf: no action IRQ in DT\n");

	det_clockevent.cpumask = cpumask_of(0);
	det_clockevent.irq = irq;
	ret = request_irq(irq, det_timer_irq, IRQF_TIMER | IRQF_NOBALANCING,
			  "det_timer", &det_clockevent);
	if (ret) {
		pr_err("det_hvf: request_irq(%d) failed: %d\n", irq, ret);
		return ret;
	}
	clockevents_config_and_register(&det_clockevent, 1000000000U, 1000, 0x7fffffffUL);
	pr_info("det_hvf: det_clock + det_timer (irq=%d, action_irq=%d) registered\n",
		irq, det_hvf_action_irq);
	return 0;
}
TIMER_OF_DECLARE(det_hvf_timer, "determinismo,hvf-timer", det_hvf_timer_init);
