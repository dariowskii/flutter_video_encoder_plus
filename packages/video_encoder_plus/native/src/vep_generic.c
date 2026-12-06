// Fallback for targets without a native encoder yet (Linux, Windows).
#include "vep.h"

int32_t vep_rgba_to_bgra_portable(const uint8_t* src, uint8_t* dst,
                                  int32_t width, int32_t height,
                                  int32_t dst_stride);

const char* vep_backend(void) { return "generic"; }

int32_t vep_h264_probe(int32_t width, int32_t height) {
  (void)width;
  (void)height;
  return -1;
}

int32_t vep_rgba_to_bgra(const uint8_t* src, uint8_t* dst, int32_t width,
                         int32_t height, int32_t dst_stride) {
  return vep_rgba_to_bgra_portable(src, dst, width, height, dst_stride);
}
