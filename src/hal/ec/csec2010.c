#include <linux/acpi.h>
#include <linux/io.h>
#include <linux/iopoll.h>
#include <linux/ioport.h>
#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/stringify.h>
#include <linux/types.h>

#include "configs/config.h"

#include "hal/bctrl.h"
#include "hal/bytes.h"
#include "hal/ioport.h"

#include "hal/ec/csec2010.h"
#include "hal/ec/ec.h"

#include "log.h"

/*
 * The board file names its chip once, in CONFIG_CHIPID. Any value other than
 * the CSEC2010's own id is a board file written for another chip, so stop the
 * build here rather than at probe time on real hardware.
 */
_Static_assert(CONFIG_CHIPID == 0x2010,
	       "CONFIG_CHIPID " __stringify(CONFIG_CHIPID) " is not the CSEC2010 chip id (0x2010)");

/*
 * CSEC2010 embedded controller.
 *
 * Finding the chip: the probe tries the config index/data port pairs
 * 0x2E/0x2F, 0x4E/0x4F and 0x914/0x915 in that order and reads config
 * registers 0x20 (id high byte) and 0x21 (id low byte) at each. The first
 * pair that answers CONFIG_CHIPID (0x2010) is the chip. When none does, the
 * probe refuses with -ENODEV.
 *
 * The register window is the ACPI Embedded Controller interface: data port
 * 0x62, and port 0x66, which is the status register when read and the command
 * register when written. Status bit 0x01 (OBF) says the EC has put a byte in
 * the data port; bit 0x02 (IBF) says the EC has not yet taken the host's last
 * byte. A read sends command 0x80 then the register number and collects one
 * byte; a write sends command 0x81, the register number, then the value.
 *
 * Two transports carry that protocol, picked once by the probe:
 *   - ACPI: the kernel's own EC driver normally owns 0x62/0x66. Its exported
 *     ec_read()/ec_write() run the protocol under the kernel's own EC lock,
 *     so this HAL never races the firmware's ACPI methods on those ports.
 *   - raw: when no ACPI EC is registered, this HAL drives the ports itself,
 *     with every wait bounded by CSEC2010_EC_TIMEOUT_US.
 *
 * 16-bit values sit low byte first: the low byte at reg, the high byte at
 * reg + 1.
 */

static struct ec_config __csec2010_cfg = {
	.index_port = 0,
	.data_port = 0,
};

static bool __csec2010_probed;
static bool __csec2010_use_acpi;

/* Wait until (status & mask) == want; 0, or -ETIMEDOUT. */
static int __csec2010_wait(u8 mask, u8 want)
{
	u8 status;

	return readx_poll_timeout(inb, CSEC2010_EC_CMD_PORT, status,
				  (status & mask) == want, 10,
				  CSEC2010_EC_TIMEOUT_US);
}

static int __csec2010_wait_ibf_clear(void)
{
	return __csec2010_wait(CSEC2010_EC_STS_IBF, 0);
}

static int __csec2010_wait_obf_set(void)
{
	return __csec2010_wait(CSEC2010_EC_STS_OBF, CSEC2010_EC_STS_OBF);
}

/* Read out a byte the EC left behind, so the next OBF is our answer. */
static void __csec2010_drain_obf(void)
{
	int i;

	for (i = 0; i < 16; i++) {
		if (!(inb(CSEC2010_EC_CMD_PORT) & CSEC2010_EC_STS_OBF))
			return;
		inb(CSEC2010_EC_DATA_PORT);
	}
}

/* One raw read transaction; the caller holds the port lock. */
static int __csec2010_raw_read(u8 reg, u8 *val)
{
	int ret;

	ret = __csec2010_wait_ibf_clear();
	if (ret)
		return ret;
	__csec2010_drain_obf();
	hal_port_write8(CSEC2010_EC_CMD_PORT, CSEC2010_EC_CMD_READ);
	ret = __csec2010_wait_ibf_clear();
	if (ret)
		return ret;
	hal_port_write8(CSEC2010_EC_DATA_PORT, reg);
	ret = __csec2010_wait_obf_set();
	if (ret)
		return ret;
	*val = hal_port_read8(CSEC2010_EC_DATA_PORT);
	return 0;
}

/* One raw write transaction; the caller holds the port lock. */
static int __csec2010_raw_write(u8 reg, u8 val)
{
	int ret;

	ret = __csec2010_wait_ibf_clear();
	if (ret)
		return ret;
	hal_port_write8(CSEC2010_EC_CMD_PORT, CSEC2010_EC_CMD_WRITE);
	ret = __csec2010_wait_ibf_clear();
	if (ret)
		return ret;
	hal_port_write8(CSEC2010_EC_DATA_PORT, reg);
	ret = __csec2010_wait_ibf_clear();
	if (ret)
		return ret;
	hal_port_write8(CSEC2010_EC_DATA_PORT, val);
	return __csec2010_wait_ibf_clear();
}

/*
 * The wdt, hwm, gpio and misc modules load separately, and each one links its
 * own copy of this file, so a mutex or spinlock here would be four private
 * locks guarding nothing between them. The kernel's I/O port resource tree is
 * the one thing all four share: request_muxed_region() on 0x62 and 0x66 makes
 * every raw transaction, from whichever module, wait for the one in flight.
 * It may sleep, which is fine: every caller is process context (sysfs, ioctl,
 * the watchdog core's callbacks). If another driver has claimed these ports
 * outright, the request fails and the raw transport reports -EBUSY.
 */
static int __csec2010_lock(void)
{
	if (!request_muxed_region(CSEC2010_EC_DATA_PORT, 1, "csec2010-ec"))
		return -EBUSY;
	if (!request_muxed_region(CSEC2010_EC_CMD_PORT, 1, "csec2010-ec")) {
		release_region(CSEC2010_EC_DATA_PORT, 1);
		return -EBUSY;
	}
	return 0;
}

static void __csec2010_unlock(void)
{
	release_region(CSEC2010_EC_CMD_PORT, 1);
	release_region(CSEC2010_EC_DATA_PORT, 1);
}

int csec2010_read(u8 reg, u8 *val)
{
	int ret;

#ifdef CONFIG_ACPI
	if (__csec2010_use_acpi) {
		ret = ec_read(reg, val);
		goto out;
	}
#endif
	ret = __csec2010_lock();
	if (ret)
		goto out;
	ret = __csec2010_raw_read(reg, val);
	__csec2010_unlock();
out:
	if (ret)
		log_err("CSEC2010 EC read of 0x%02X failed: %d\n", reg, ret);
	return ret;
}

int csec2010_write(u8 reg, u8 val)
{
	int ret;

#ifdef CONFIG_ACPI
	if (__csec2010_use_acpi) {
		ret = ec_write(reg, val);
		goto out;
	}
#endif
	ret = __csec2010_lock();
	if (ret)
		goto out;
	ret = __csec2010_raw_write(reg, val);
	__csec2010_unlock();
out:
	if (ret)
		log_err("CSEC2010 EC write of 0x%02X to 0x%02X failed: %d\n",
			val, reg, ret);
	return ret;
}

/*
 * Read high, low, then high again. If the high byte moved, the low byte was
 * read across a carry, so read it once more and pair it with the new high.
 */
int csec2010_read16(u8 reg, u16 *val)
{
	u8 low, high, high2;
	int ret;

	ret = csec2010_read(reg + 1, &high);
	if (ret)
		return ret;
	ret = csec2010_read(reg, &low);
	if (ret)
		return ret;
	ret = csec2010_read(reg + 1, &high2);
	if (ret)
		return ret;
	if (high != high2) {
		ret = csec2010_read(reg, &low);
		if (ret)
			return ret;
	}
	*val = UINT16_FROM_BYTES(high2, low);
	return 0;
}

int csec2010_write16(u8 reg, u16 val)
{
	int ret;

	ret = csec2010_write(reg, UINT16_LOBYTE(val));
	if (ret)
		return ret;
	return csec2010_write(reg + 1, UINT16_HIBYTE(val));
}

static u16 __csec2010_find(void)
{
	static const u16 index_ports[] = { 0x2E, 0x4E, 0x914 };
	u8 high, low;
	u16 id = 0;
	size_t i;

	for (i = 0; i < ARRAY_SIZE(index_ports); i++) {
		if (!request_muxed_region(index_ports[i], 2, "csec2010")) {
			log_debug("config port 0x%X is busy, skipped\n",
				  index_ports[i]);
			continue;
		}
		__csec2010_cfg.index_port = index_ports[i];
		__csec2010_cfg.data_port = index_ports[i] + 1;
		high = ec_read8(&csec2010_dev, CSEC2010_CFG_REG_ID_HIGH);
		low = ec_read8(&csec2010_dev, CSEC2010_CFG_REG_ID_LOW);
		release_region(index_ports[i], 2);

		id = UINT16_FROM_BYTES(high, low);
		log_debug("config port 0x%X: id 0x%04X\n", index_ports[i], id);
		if (id == CONFIG_CHIPID)
			return id;
	}
	return id;
}

static s32 __csec2010_probe(void)
{
	u16 id;
	u8 v = 0;
	int ret;

	if (__csec2010_probed)
		return 0;

	id = __csec2010_find();
	if (id != CONFIG_CHIPID) {
		log_err("CSEC2010 EC not found: expected id 0x%04X, last read 0x%04X\n",
			CONFIG_CHIPID, id);
		return -ENODEV;
	}

#ifdef CONFIG_ACPI
	__csec2010_use_acpi = (ec_read(0x00, &v) == 0);
#endif
	if (__csec2010_use_acpi) {
		log_info("CSEC2010 EC: using ACPI EC transport\n");
	} else {
		log_info("CSEC2010 EC: no ACPI EC registered, using raw port transport\n");
		/* A raw window that does not answer is a load failure. */
		ret = csec2010_read(0x00, &v);
		if (ret)
			return ret;
	}

	csec2010_desc.chip_id = id;
	__csec2010_probed = true;
	return 0;
}

/*
 * Only probe goes through ec_operation: the sub-HALs call the csec2010_*
 * functions above, which return an errno where ec_operation's read/write
 * shapes cannot.
 */
static struct ec_operation __csec2010_ops = {
	.probe = __csec2010_probe,
};

struct ec_device csec2010_dev = {
	.cfg = &__csec2010_cfg,
	.ops = &__csec2010_ops,
};

struct bctrl_desc csec2010_desc = {
	.type = BCTRL_TYPE_EC,
	.mask = (BCTRL_DRIVER_WATCHDOG | BCTRL_DRIVER_HWMON |
		 BCTRL_DRIVER_GPIO),
	.chip_id = 0,
	.priv = (void *)&csec2010_dev,
};
