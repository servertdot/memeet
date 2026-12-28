#ifndef MEMEET_BRIDGE_H
#define MEMEET_BRIDGE_H

#include <stdint.h>
#include "tinyasr.h"

#ifdef __cplusplus
extern "C" {
#endif

/* Configures tinyasr to parallelize compute steps via macOS Grand Central Dispatch (dispatch_apply_f)
 * using Apple Silicon performance cores (or explicit thread count if threads > 0). */
uint32_t memeet_tinyasr_enable_gcd(tinyasr_models *m, uint32_t threads);

#ifdef __cplusplus
}
#endif

#endif
