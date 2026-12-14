#include <stddef.h>
#include <stdint.h>
#include <stdatomic.h>

enum {
    DAX_WINDOW_BYTES = 2 * 1024 * 1024,
    MAPPED_BYTES = 12 * 1024 * 1024,
    FRAME_BYTES = 1920 * 1200 * 4,
};

struct SharedControl {
    _Atomic uint32_t sequence;
    _Atomic uint32_t enabled;
};

_Static_assert(offsetof(struct SharedControl, enabled) == 4, "shared control ABI");
_Static_assert(DAX_WINDOW_BYTES + FRAME_BYTES <= MAPPED_BYTES, "shared frame bounds");

__attribute__((visibility("default")))
int steaming_shared_frame(void *mapping, uint32_t sequence, const void *source,
                          void *(*copy)(void *, const void *, size_t))
{
    uint8_t *base = mapping;
    struct SharedControl *control = mapping;
    if (sequence == 0) {
        /*
         * Establish a writable guest mapping for every DAX window before any
         * frame is published. The first byte is outside the controls and the
         * other touched bytes belong to the still-unpublished pixel slot.
         */
        volatile uint8_t *writable = base;
        for (size_t offset = 0; offset < MAPPED_BYTES; offset += DAX_WINDOW_BYTES) {
            writable[offset + 32768] = 0;
        }
        return 0;
    }
    if (atomic_load_explicit(&control->enabled, memory_order_acquire) != 1) {
        return 0;
    }
    copy(base + DAX_WINDOW_BYTES, source, FRAME_BYTES);
    atomic_store_explicit(&control->sequence, sequence, memory_order_release);
    return 1;
}
