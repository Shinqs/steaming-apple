#ifndef STEAMING_PACKED_BGR_H
#define STEAMING_PACKED_BGR_H

#include <stddef.h>
#include <stdint.h>

// Convert contiguous little-endian XRGB8888 bytes (B, G, R, ignored) to BGR888.
// The buffers must not overlap. Returns the bytes written, or zero on empty or invalid input.
__attribute__((visibility("default")))
size_t steaming_pack_xrgb8888_bgr888(const uint8_t *restrict source, size_t source_bytes,
                                    uint8_t *restrict destination, size_t destination_bytes);

#endif
