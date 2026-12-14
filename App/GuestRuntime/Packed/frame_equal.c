#include <arm_neon.h>
#include <stddef.h>
#include <stdint.h>

__attribute__((visibility("default")))
int steaming_frames_equal(const uint8_t *left, const uint8_t *right, size_t size) {
    while (size >= 64) {
        const uint8x16_t first = veorq_u8(vld1q_u8(left), vld1q_u8(right));
        const uint8x16_t second = veorq_u8(vld1q_u8(left + 16), vld1q_u8(right + 16));
        const uint8x16_t third = veorq_u8(vld1q_u8(left + 32), vld1q_u8(right + 32));
        const uint8x16_t fourth = veorq_u8(vld1q_u8(left + 48), vld1q_u8(right + 48));
        if (vmaxvq_u8(vorrq_u8(vorrq_u8(first, second), vorrq_u8(third, fourth))) != 0) return 0;
        left += 64;
        right += 64;
        size -= 64;
    }

    while (size >= 16) {
        if (vmaxvq_u8(veorq_u8(vld1q_u8(left), vld1q_u8(right))) != 0) return 0;
        left += 16;
        right += 16;
        size -= 16;
    }
    for (size_t i = 0; i < size; i++) {
        if (left[i] != right[i]) return 0;
    }
    return 1;
}
