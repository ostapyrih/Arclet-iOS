/* SPDX-License-Identifier: GPL-2.0-or-later */
#include <assert.h>

#include "arclet-studio-battery.h"

int main(void)
{
    /* Existing laptop/H1/Mono/audio/SD options must not be rewritten. */
    const uint32_t profile_flags = 0x3500;
    uint32_t config = ARCLET_STUDIO_CONFIG_MAGIC | profile_flags | 0x50;
    const uint16_t states[] = {0x8039, 0xc064, 0x4000, 0x0039, 0x00ff, 0x80ff};
    for (unsigned i = 0; i < sizeof(states) / sizeof(*states); ++i) {
        config = arclet_studio_battery_merge(config, states[i]);
        assert(config == (ARCLET_STUDIO_CONFIG_MAGIC | profile_flags | states[i]));
    }
    assert(arclet_studio_battery_merge(config, 0xfffe) ==
           (ARCLET_STUDIO_CONFIG_MAGIC | profile_flags | 0xc0ff));
    assert(arclet_studio_battery_merge(0, 0x8039) == 0);
    assert(arclet_studio_battery_merge(0x41420050, 0x8039) == 0x41420050);
    return 0;
}
