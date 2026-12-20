/* SPDX-License-Identifier: GPL-2.0-or-later */
#ifndef ARCLET_FRAME_CONTRACT_H
#define ARCLET_FRAME_CONTRACT_H

#include <stdbool.h>
#include <stdint.h>

enum { ARCLET_FRAME_WIDTH = 320, ARCLET_FRAME_HEIGHT = 240,
       ARCLET_FRAME_BYTES = ARCLET_FRAME_WIDTH * ARCLET_FRAME_HEIGHT * 2 };

static inline bool arclet_ios_frame_complete(bool committed, bool rgb565,
                                             unsigned width, unsigned height,
                                             unsigned x0, unsigned y0, unsigned x1, unsigned y1,
                                             uint32_t guest_addr)
{
    return committed && rgb565 && width == ARCLET_FRAME_WIDTH && height == ARCLET_FRAME_HEIGHT &&
           x0 == 0 && y0 == 0 && x1 == width && y1 == height &&
           guest_addr == UINT32_C(0x20000000);
}

#endif
