#include <stdlib.h>
#include <string.h>

#include "vep.h"

int32_t vep_abi_version(void) { return 1; }

uint8_t* vep_buffer_alloc(int64_t size) {
  void* buffer = NULL;
  if (posix_memalign(&buffer, 64, (size_t)size) != 0) return NULL;
  return (uint8_t*)buffer;
}

void vep_buffer_free(uint8_t* buffer) { free(buffer); }

void vep_copy(const uint8_t* src, uint8_t* dst, int64_t size) {
  memcpy(dst, src, (size_t)size);
}

// Portable swizzle; clang vectorises it at -O3 (NEON on Android).
int32_t vep_rgba_to_bgra_portable(const uint8_t* src, uint8_t* dst,
                                  int32_t width, int32_t height,
                                  int32_t dst_stride) {
  for (int32_t y = 0; y < height; y++) {
    const uint8_t* in = src + (int64_t)y * width * 4;
    uint8_t* out = dst + (int64_t)y * dst_stride;
    for (int32_t x = 0; x < width * 4; x += 4) {
      out[x] = in[x + 2];
      out[x + 1] = in[x + 1];
      out[x + 2] = in[x];
      out[x + 3] = in[x + 3];
    }
  }
  return 0;
}
