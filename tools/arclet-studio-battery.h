/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef ARCLET_STUDIO_BATTERY_H
#define ARCLET_STUDIO_BATTERY_H

#include <stdint.h>

/* Existing virtual Studio S3 hardware word, not guest flash or guest UART.
 * Wire contract: high halfword 0x4143; bits 0..7 percent (0xff unknown);
 * bits 14..15 power (0 unknown, 1 unplugged, 2 charging, 3 full).
 * All remaining bits still belong to board, SD and audio configuration. */
#define ARCLET_STUDIO_CONFIG_ADDRESS UINT32_C(0x20030000)
#define ARCLET_STUDIO_CONFIG_MAGIC UINT32_C(0x41430000)
#define ARCLET_STUDIO_BATTERY_MASK UINT32_C(0x0000c0ff)
#define ARCLET_STUDIO_UNKNOWN_PERCENT UINT32_C(0xff)

static inline uint32_t arclet_studio_battery_merge(uint32_t config, uint16_t sample)
{
    if ((config & UINT32_C(0xffff0000)) != ARCLET_STUDIO_CONFIG_MAGIC) {
        return config;
    }
    const uint32_t percent = sample & UINT32_C(0xff);
    const uint32_t level = percent <= 100 ? percent : ARCLET_STUDIO_UNKNOWN_PERCENT;
    return (config & ~ARCLET_STUDIO_BATTERY_MASK) | (sample & UINT32_C(0xc000)) | level;
}

#endif
