#include <assert.h>
#include "arclet-frame-contract.h"

int main(void)
{
    const uint32_t vram = UINT32_C(0x20000000);
    assert(arclet_ios_frame_complete(true, true, 320, 240, 0, 0, 320, 240, vram));
    assert(!arclet_ios_frame_complete(false, true, 320, 240, 0, 0, 320, 240, vram));
    assert(!arclet_ios_frame_complete(true, false, 320, 240, 0, 0, 320, 240, vram));
    assert(!arclet_ios_frame_complete(true, true, 320, 240, 0, 0, 320, 239, vram));
    assert(!arclet_ios_frame_complete(true, true, 320, 240, 0, 0, 319, 240, vram));
    assert(!arclet_ios_frame_complete(true, true, 320, 240, 0, 1, 320, 240, vram));
    assert(!arclet_ios_frame_complete(true, true, 320, 240, 1, 0, 320, 240, vram));
    assert(!arclet_ios_frame_complete(true, true, 319, 240, 0, 0, 319, 240, vram));
    assert(!arclet_ios_frame_complete(true, true, 320, 239, 0, 0, 320, 239, vram));
    assert(!arclet_ios_frame_complete(true, true, 320, 240, 0, 0, 320, 240, vram + 1));
    return 0;
}
