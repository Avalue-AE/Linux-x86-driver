#include <linux/delay.h>
#include <linux/io.h>
#include <linux/module.h>
#include <linux/types.h>

#include "configs/config.h"

#include "hal/ec/csec2010.h"

#include "hal/bctrl.h"
#include "hal/wdt.h"

#include "log.h"

/*
 * Every register address comes from the board's CONFIG_WDT_* keys.
 * CONFIG_WDT_ENABLE 0 means the board has no enable register: the timeout
 * register is the countdown itself, and stop writes 0 to it, as the ITE EC does.
 */

struct bctrl_desc *hal_wdt_desc(void)
{
	return &csec2010_desc;
}

s32 hal_wdt_init(void)
{
	return csec2010_dev.ops->probe();
}

void hal_wdt_exit(void)
{
	/* nothing to undo */
}

/* Set while the EC counter runs; a timeout write then also pings it. */
static bool __wdt_running;

/*
 * Pause between disabling and re-enabling the counter in a ping. Shorter gaps
 * sometimes leave the countdown unreloaded.
 */
#define CSEC2010_WDT_PING_GAP_MS 1000

/*
 * Tries at the enable write that ends a ping. The counter is off from the
 * disable until that write lands, and an off counter does not reset a hung
 * board, so one failed write is tried again before the ping gives up.
 */
#define CSEC2010_WDT_ENABLE_TRIES 3

void hal_wdt_start(void)
{
	int ret = 0;

	if (CONFIG_WDT_ENABLE)
		ret = csec2010_write(CONFIG_WDT_ENABLE, 0x01);
	if (ret) {
		log_err("CSEC2010 WDT start failed: ret %d\n", ret);
		return;
	}
	__wdt_running = true;
}

void hal_wdt_stop(void)
{
	int ret;

	__wdt_running = false;
	if (CONFIG_WDT_ENABLE)
		ret = csec2010_write(CONFIG_WDT_ENABLE, 0x00);
	else
		ret = csec2010_write16(CONFIG_WDT_TIMEOUT_LOW, 0);
	if (ret)
		log_err("CSEC2010 WDT stop failed: ret %d\n", ret);
}

u16 hal_wdt_max_timeout(void)
{
	return 0xFFFF;
}

/*
 * The EC loads its countdown from the timeout register when the enable bit goes
 * 0 -> 1, and clears it when the bit goes 1 -> 0. A timeout write alone does not
 * restart a running countdown, so a ping while running is a disable and enable
 * pair. The timeout write comes first, so a changed time takes effect too.
 */
void hal_wdt_write(u16 time)
{
	int ret;
	int try;

	ret = csec2010_write16(CONFIG_WDT_TIMEOUT_LOW, time);
	if (ret) {
		log_err("CSEC2010 WDT write timeout failed: time %u, ret %d\n",
			time, ret);
		return;
	}
	if (!__wdt_running || !CONFIG_WDT_ENABLE)
		return;
	ret = csec2010_write(CONFIG_WDT_ENABLE, 0x00);
	if (ret) {
		log_err("CSEC2010 WDT ping disable failed: ret %d, the countdown was not reloaded\n",
			ret);
		return;
	}
	msleep(CSEC2010_WDT_PING_GAP_MS);
	for (try = 0; try < CSEC2010_WDT_ENABLE_TRIES; try++) {
		ret = csec2010_write(CONFIG_WDT_ENABLE, 0x01);
		if (!ret)
			break;
	}
	if (ret)
		log_err("CSEC2010 WDT ping enable failed: ret %d, the counter is off until the next ping\n",
			ret);
}

u16 hal_wdt_read(void)
{
	u16 v;
	int ret;

	ret = csec2010_read16(CONFIG_WDT_TIMER_LOW, &v);
	if (ret) {
		log_err("CSEC2010 WDT read countdown failed: ret %d\n", ret);
		return 0;
	}
	return v;
}
