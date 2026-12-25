// Shared between the root service and the virtual pads (same dext process).
#ifndef PadControl_h
#define PadControl_h

#include <stdint.h>

// Up to four virtual pads: slot 0 always exists, slots 1...3 are created and
// removed on request so the system only sees pads that are in use.
static const uint32_t kMaxPads = 4;

// Ask the root service to make `count` pads exist (clamped to 1...kMaxPads).
// Safe to call from any pad's queue; the work runs on the root's queue.
void VirtualProCon2RequestPadCount(uint32_t count);

#endif
