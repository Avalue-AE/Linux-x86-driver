#include <linux/kernel.h>
#include <linux/module.h>
#include <linux/string.h>
#include <linux/types.h>

#include "configs/config.h"

#include "hal/ec/csec2010.h"

#include "hal/bctrl.h"
#include "hal/hwm.h"

#include "log.h"

/*
 * CSEC2010 hardware monitor. The EC has two voltage, two temperature, one fan
 * and two PWM slots; each table below holds exactly that many entries, so a
 * board's CONFIG_HWM_*_NUM must match them.
 *
 *   voltage      16-bit, low byte at REG, in millivolts (times LSB, then the
 *                R1/R2 divider when both are set)
 *   temperature  one signed byte, degrees Celsius
 *   fan          16-bit, low byte at REG, in RPM
 *   PWM          one byte holding a percentage, 0-100, read and written as it
 *                stands (no 0-255 scaling, unlike the ITE HAL)
 */

static const u8 hal_hwm_in_map[CONFIG_HWM_VOLTAGE_NUM] = CONFIG_HWM_VOLTAGE_MAP;
static struct hal_hwm_sensor csec2010_hwm_ins[CONFIG_HWM_VOLTAGE_NUM] = {
#if CONFIG_HWM_VOLTAGE_0_ENABLE
	HWM_SENSOR_ATTR(CONFIG_HWM_VOLTAGE_0_LABEL, HWM_SENSOR_TYPE_VOLTAGE,
			CONFIG_HWM_VOLTAGE_0_REG, CONFIG_HWM_VOLTAGE_0_LSB,
			CONFIG_HWM_VOLTAGE_0_R1, CONFIG_HWM_VOLTAGE_0_R2,
			hal_hwm_in_read, NULL),
#else
	HWM_SENSOR_NONE,
#endif

#if CONFIG_HWM_VOLTAGE_1_ENABLE
	HWM_SENSOR_ATTR(CONFIG_HWM_VOLTAGE_1_LABEL, HWM_SENSOR_TYPE_VOLTAGE,
			CONFIG_HWM_VOLTAGE_1_REG, CONFIG_HWM_VOLTAGE_1_LSB,
			CONFIG_HWM_VOLTAGE_1_R1, CONFIG_HWM_VOLTAGE_1_R2,
			hal_hwm_in_read, NULL),
#else
	HWM_SENSOR_NONE,
#endif
};

static const u8 hal_hwm_temp_map[CONFIG_HWM_TEMPERATURE_NUM] =
	CONFIG_HWM_TEMPERATURE_MAP;
static struct hal_hwm_sensor csec2010_hwm_temps[CONFIG_HWM_TEMPERATURE_NUM] = {
#if CONFIG_HWM_TEMPERATURE_0_ENABLE
	HWM_SENSOR_ATTR(
		CONFIG_HWM_TEMPERATURE_0_LABEL, HWM_SENSOR_TYPE_TEMPERATURE,
		CONFIG_HWM_TEMPERATURE_0_REG, 0, 0, 0, hal_hwm_temp_read, NULL),
#else
	HWM_SENSOR_NONE,
#endif

#if CONFIG_HWM_TEMPERATURE_1_ENABLE
	HWM_SENSOR_ATTR(
		CONFIG_HWM_TEMPERATURE_1_LABEL, HWM_SENSOR_TYPE_TEMPERATURE,
		CONFIG_HWM_TEMPERATURE_1_REG, 0, 0, 0, hal_hwm_temp_read, NULL),
#else
	HWM_SENSOR_NONE,
#endif
};

static const u8 hal_hwm_fan_map[CONFIG_HWM_FAN_NUM] = CONFIG_HWM_FAN_MAP;
static struct hal_hwm_sensor csec2010_hwm_fans[CONFIG_HWM_FAN_NUM] = {
#if CONFIG_HWM_FAN_0_ENABLE
	HWM_SENSOR_ATTR(CONFIG_HWM_FAN_0_LABEL, HWM_SENSOR_TYPE_FAN_SPEED,
			CONFIG_HWM_FAN_0_REG_SPEED, CONFIG_HWM_FAN_0_SPEED_STEP,
			0, 0, hal_hwm_fan_read, NULL),
#else
	HWM_SENSOR_NONE,
#endif
};

static const u8 hal_hwm_pwm_map[CONFIG_HWM_PWM_NUM] = CONFIG_HWM_PWM_MAP;
static struct hal_hwm_sensor csec2010_hwm_pwms[CONFIG_HWM_PWM_NUM] = {
#if CONFIG_HWM_PWM_0_ENABLE
	HWM_SENSOR_ATTR(CONFIG_HWM_PWM_0_LABEL, HWM_SENSOR_TYPE_PWM,
			CONFIG_HWM_PWM_0_REG, 0, 0, 0, hal_hwm_pwm_read,
			hal_hwm_pwm_write),
#else
	HWM_SENSOR_NONE,
#endif

#if CONFIG_HWM_PWM_1_ENABLE
	HWM_SENSOR_ATTR(CONFIG_HWM_PWM_1_LABEL, HWM_SENSOR_TYPE_PWM,
			CONFIG_HWM_PWM_1_REG, 0, 0, 0, hal_hwm_pwm_read,
			hal_hwm_pwm_write),
#else
	HWM_SENSOR_NONE,
#endif
};

struct hal_hwm_sensor *hwm_sensors[] = {
	csec2010_hwm_ins, csec2010_hwm_temps, csec2010_hwm_fans,
	csec2010_hwm_pwms, NULL,
};

static struct hal_hwm_sensor *__get_hal_sensor(u8 index, const u8 *map,
					       struct hal_hwm_sensor *sensors,
					       u8 max)
{
	struct hal_hwm_sensor *sensor;

	if (index >= max || map[index] == 0)
		return NULL;

	sensor = &sensors[index];
	if (sensor->type == HWM_SENSOR_TYPE_NONE)
		return NULL;

	return sensor;
}

struct hal_hwm_sensor *hal_hwm_in(u8 index)
{
	return __get_hal_sensor(index, hal_hwm_in_map, csec2010_hwm_ins,
				CONFIG_HWM_VOLTAGE_NUM);
}

s32 hal_hwm_in_read(struct hal_hwm_sensor *sensor)
{
	u16 raw;
	s32 voltage;
	int ret;

	if (sensor == NULL || sensor->type != HWM_SENSOR_TYPE_VOLTAGE)
		return -EINVAL;

	ret = csec2010_read16(sensor->reg, &raw);
	if (ret)
		return ret;

	voltage = raw * sensor->lsb;
	if (sensor->resistor_r1 != 0 && sensor->resistor_r2 != 0)
		voltage = voltage *
			  (sensor->resistor_r1 + sensor->resistor_r2) /
			  sensor->resistor_r2;

	log_debug("HAL HWM voltage read[0x%02X]: raw=0x%04X, %d mV\n",
		  sensor->reg, raw, voltage);
	return voltage;
}

struct hal_hwm_sensor *hal_hwm_temp(u8 index)
{
	return __get_hal_sensor(index, hal_hwm_temp_map, csec2010_hwm_temps,
				CONFIG_HWM_TEMPERATURE_NUM);
}

s32 hal_hwm_temp_read(struct hal_hwm_sensor *sensor)
{
	u8 raw;
	int ret;

	if (sensor == NULL || sensor->type != HWM_SENSOR_TYPE_TEMPERATURE)
		return -EINVAL;

	ret = csec2010_read(sensor->reg, &raw);
	if (ret)
		return ret;

	log_debug("HAL HWM temperature read[0x%02X]: raw=0x%02X\n",
		  sensor->reg, raw);
	return (s32)(s8)raw * 1000;
}

struct hal_hwm_sensor *hal_hwm_fan(u8 index)
{
	return __get_hal_sensor(index, hal_hwm_fan_map, csec2010_hwm_fans,
				CONFIG_HWM_FAN_NUM);
}

s32 hal_hwm_fan_read(struct hal_hwm_sensor *sensor)
{
	u16 raw;
	int ret;

	if (sensor == NULL || sensor->type != HWM_SENSOR_TYPE_FAN_SPEED)
		return -EINVAL;

	ret = csec2010_read16(sensor->reg, &raw);
	if (ret)
		return ret;

	log_debug("HAL HWM fan read[0x%02X]: %u RPM\n", sensor->reg, raw);
	return raw;
}

struct hal_hwm_sensor *hal_hwm_pwm(u8 index)
{
	return __get_hal_sensor(index, hal_hwm_pwm_map, csec2010_hwm_pwms,
				CONFIG_HWM_PWM_NUM);
}

s32 hal_hwm_pwm_read(struct hal_hwm_sensor *sensor)
{
	u8 raw;
	int ret;

	if (sensor == NULL || sensor->type != HWM_SENSOR_TYPE_PWM)
		return -EINVAL;

#if CONFIG_HWM_PWM_WRITE_ONLY
	return -EACCES;
#endif

	ret = csec2010_read(sensor->reg, &raw);
	if (ret)
		return ret;

	log_debug("HAL HWM PWM read[0x%02X]: %u %%\n", sensor->reg, raw);
	return raw > 100 ? 100 : raw;
}

s32 hal_hwm_pwm_write(struct hal_hwm_sensor *sensor, const char *buf,
		      size_t count)
{
	u32 duty;
	int ret;

	if (sensor == NULL || sensor->type != HWM_SENSOR_TYPE_PWM)
		return -EINVAL;

	ret = kstrtou32(buf, 10, &duty);
	if (ret)
		return ret;
	if (duty > 100)
		duty = 100;

	ret = csec2010_write(sensor->reg, (u8)duty);
	if (ret)
		return ret;

	log_debug("HAL HWM PWM write[0x%02X]: %u %%\n", sensor->reg, duty);
	return count;
}

struct bctrl_desc *hal_hwm_desc(void)
{
	return &csec2010_desc;
}

struct hal_hwm_sensor **hal_hwm_sensors(void)
{
	return hwm_sensors;
}

s32 hal_hwm_init(void)
{
	return csec2010_dev.ops->probe();
}

void hal_hwm_exit(void)
{
	/* nothing to undo */
}
