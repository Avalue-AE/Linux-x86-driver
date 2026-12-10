#include <linux/module.h>
#include <linux/mutex.h>
#include <linux/types.h>

#include "configs/config.h"

#include "hal/ec/csec2010.h"

#include "hal/bctrl.h"
#include "hal/gpio.h"

#include "log.h"

/*
 * CSEC2010 EC GPIO.
 *
 * The lines are bits of EC-window registers, reached through csec2010_read()
 * and csec2010_write(); there is no SMBus host and no MAKE_GPIO_PROTOCOL.
 * Only the fixed-direction model exists on this EC: CONFIG_GPIO_DIR_MASK
 * names the logical pins that are outputs, input pins read from
 * CONFIG_GPIO_REG_INPUT and output pins from CONFIG_GPIO_REG_OUTPUT. The two
 * may be one register (on ESM-KX60GC, 0x1A carries GPI in bits 3:0 and GPO in
 * bits 7:4). Per-line bit positions come from CONFIG_GPIO_PIN_MAP.
 *
 * A write is a read-modify-write of CONFIG_GPIO_REG_OUTPUT, so when that
 * register also carries inputs, their current levels are written back with
 * it; the EC is expected to ignore writes to its input bits. TODO verify
 */
#if !CONFIG_GPIO_DIR_FIXED
#error "the CSEC2010 GPIO HAL implements only CONFIG_GPIO_DIR_FIXED=1"
#endif

static const u16 hal_gpio_map[CONFIG_GPIO_PIN_NUM] = CONFIG_GPIO_PIN_MAP;

/* Keeps a read from landing inside a write's read-modify-write. */
static DEFINE_MUTEX(hal_gpio_lock);

static inline bool __pin_is_output(u16 pin)
{
	return (CONFIG_GPIO_DIR_MASK & BIT(pin)) != 0;
}

struct bctrl_desc *hal_gpio_desc(void)
{
	return &csec2010_desc;
}

s32 hal_gpio_init(void)
{
	return csec2010_dev.ops->probe();
}

void hal_gpio_exit(void)
{
	/* nothing to undo */
}

s32 hal_gpio_read_value(struct bctrl_desc *dev, u16 pin, u16 *out)
{
	u8 buf;
	int ret;

	if (pin >= CONFIG_GPIO_PIN_NUM)
		return -EINVAL;

	mutex_lock(&hal_gpio_lock);
	ret = csec2010_read(__pin_is_output(pin) ? CONFIG_GPIO_REG_OUTPUT :
						   CONFIG_GPIO_REG_INPUT,
			    &buf);
	mutex_unlock(&hal_gpio_lock);
	if (ret)
		return ret;

	*out = (buf & BIT(hal_gpio_map[pin])) ? 1 : 0;
	log_debug("Read GPIO value at pin %u: %u\n", pin, *out);
	return 0;
}

s32 hal_gpio_write_value(struct bctrl_desc *dev, u16 pin, u16 val)
{
	u8 mask, buf;
	int ret;

	if (pin >= CONFIG_GPIO_PIN_NUM)
		return -EINVAL;
	if (!__pin_is_output(pin)) {
		log_err("GPIO pin %u is a fixed input, cannot drive it\n", pin);
		return -EPERM;
	}

	mask = BIT(hal_gpio_map[pin]);
	mutex_lock(&hal_gpio_lock);
	ret = csec2010_read(CONFIG_GPIO_REG_OUTPUT, &buf);
	if (!ret) {
		buf = val ? (buf | mask) : (buf & ~mask);
		ret = csec2010_write(CONFIG_GPIO_REG_OUTPUT, buf);
	}
	mutex_unlock(&hal_gpio_lock);
	if (ret)
		return ret;

	log_debug("Wrote GPIO value at pin %u: %u\n", pin, val);
	return 0;
}

s32 hal_gpio_read_direction(struct bctrl_desc *dev, u16 pin, u16 *out)
{
	if (pin >= CONFIG_GPIO_PIN_NUM)
		return -EINVAL;

	/* 1 = input, 0 = output */
	*out = __pin_is_output(pin) ? 0 : 1;
	return 0;
}

s32 hal_gpio_write_direction(struct bctrl_desc *dev, u16 pin, u16 dir)
{
	if (pin >= CONFIG_GPIO_PIN_NUM)
		return -EINVAL;

	/* Accept a request that matches the fixed direction, refuse a change. */
	if ((dir ? 1 : 0) != (__pin_is_output(pin) ? 0 : 1)) {
		log_err("GPIO pin %u has a fixed direction, cannot change it\n",
			pin);
		return -EOPNOTSUPP;
	}
	return 0;
}
