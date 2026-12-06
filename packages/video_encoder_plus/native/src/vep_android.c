// Android backend: NDK MediaCodec.
#include <media/NdkMediaCodec.h>

#include "vep.h"

int32_t vep_rgba_to_bgra_portable(const uint8_t* src, uint8_t* dst,
                                  int32_t width, int32_t height,
                                  int32_t dst_stride);

const char* vep_backend(void) { return "android"; }

int32_t vep_h264_probe(int32_t width, int32_t height) {
  (void)width;
  (void)height;
  AMediaCodec* codec = AMediaCodec_createEncoderByType("video/avc");
  if (codec == NULL) return 0;
  AMediaCodec_delete(codec);
  return 1;
}

int32_t vep_rgba_to_bgra(const uint8_t* src, uint8_t* dst, int32_t width,
                         int32_t height, int32_t dst_stride) {
  return vep_rgba_to_bgra_portable(src, dst, width, height, dst_stride);
}
