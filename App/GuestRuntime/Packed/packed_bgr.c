#include "packed_bgr.h"

#include <arm_neon.h>

size_t steaming_pack_xrgb8888_bgr888(const uint8_t *restrict source, size_t source_bytes,
                                    uint8_t *restrict destination, size_t destination_bytes) {
    const size_t count = source_bytes / 4;
    if (source == NULL || destination == NULL || source_bytes % 4 != 0 ||
        count > destination_bytes / 3) {
        return 0;
    }

    size_t index = 0;
    for (; count - index >= 16; index += 16) {
        const uint8x16x4_t pixels = vld4q_u8(source + index * 4);
        const uint8x16x3_t colors = {{pixels.val[0], pixels.val[1], pixels.val[2]}};
        vst3q_u8(destination + index * 3, colors);
    }
    for (; index < count; ++index) {
        const uint8_t *pixel = source + index * 4;
        uint8_t *color = destination + index * 3;
        color[0] = pixel[0];
        color[1] = pixel[1];
        color[2] = pixel[2];
    }
    return count * 3;
}
