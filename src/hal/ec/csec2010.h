
#ifndef __HAL_EC_CSEC2010_H__
#define __HAL_EC_CSEC2010_H__

#include <linux/types.h>

#include "hal/ec/ec.h"

/* Config-space chip id registers */
#define CSEC2010_CFG_REG_ID_HIGH 0x20
#define CSEC2010_CFG_REG_ID_LOW 0x21

/* EC register window ports */
#define CSEC2010_EC_DATA_PORT 0x62
#define CSEC2010_EC_CMD_PORT 0x66

/* EC commands */
#define CSEC2010_EC_CMD_READ 0x80
#define CSEC2010_EC_CMD_WRITE 0x81

/* EC status bits */
#define CSEC2010_EC_STS_OBF 0x01
#define CSEC2010_EC_STS_IBF 0x02

/* EC timeout in microseconds */
#define CSEC2010_EC_TIMEOUT_US 50000

/*
 * Register access through the EC window. Each returns 0 or a negative errno
 * and logs its own failure; 16-bit values are low byte first.
 */
int csec2010_read(u8 reg, u8 *val);
int csec2010_write(u8 reg, u8 val);
int csec2010_read16(u8 reg, u16 *val);
int csec2010_write16(u8 reg, u16 val);

extern struct ec_device csec2010_dev;
extern struct bctrl_desc csec2010_desc;

#endif /* __HAL_EC_CSEC2010_H__ */
