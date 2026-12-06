// Shared helpers of the native backends; not part of the C ABI.
#ifndef VEP_INTERNAL_H
#define VEP_INTERNAL_H

#include "vep.h"

// VEP_OK when config is usable by any backend, else VEP_E_ARGUMENT.
int32_t vep_check_config(const vep_config* config);

// Portable RGBA to BGRA copy (rows of dst_stride bytes).
int32_t vep_rgba_to_bgra_portable(const uint8_t* src, uint8_t* dst,
                                  int32_t width, int32_t height,
                                  int32_t dst_stride);

// Duration of one nominal frame, in ticks of config->timescale (>= 1).
int64_t vep_frame_ticks(const vep_config* config);

#endif  // VEP_INTERNAL_H
