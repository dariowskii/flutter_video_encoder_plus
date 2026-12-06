// Android backend: NDK MediaCodec.
#include <media/NdkMediaCodec.h>

#include <stddef.h>

#include "vep_internal.h"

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

// Encoder: not built yet on Android.
vep_encoder* vep_encoder_open(const char* path, const vep_config* config,
                              int64_t user, vep_callback callback,
                              int32_t* out_code) {
  (void)path;
  (void)config;
  (void)user;
  (void)callback;
  if (out_code != NULL) *out_code = VEP_E_UNSUPPORTED;
  return NULL;
}

int32_t vep_encoder_append(vep_encoder* encoder, const uint8_t* rgba,
                           int64_t pts) {
  (void)encoder;
  (void)rgba;
  (void)pts;
  return VEP_E_UNSUPPORTED;
}

int32_t vep_encoder_free_slots(vep_encoder* encoder) {
  (void)encoder;
  return 0;
}

int32_t vep_encoder_finish(vep_encoder* encoder, int64_t end_pts) {
  (void)encoder;
  (void)end_pts;
  return VEP_E_UNSUPPORTED;
}

void vep_encoder_cancel(vep_encoder* encoder) { (void)encoder; }

void vep_encoder_destroy(vep_encoder* encoder) { (void)encoder; }

const char* vep_encoder_error(vep_encoder* encoder) {
  (void)encoder;
  return "not built yet on Android";
}
