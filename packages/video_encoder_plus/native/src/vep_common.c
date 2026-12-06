#include <stdlib.h>
#include <string.h>

#include "vep_internal.h"

int32_t vep_abi_version(void) { return VEP_ABI_VERSION; }

int32_t vep_config_size(void) { return (int32_t)sizeof(vep_config); }

int32_t vep_check_config(const vep_config* c) {
  if (c == NULL) return VEP_E_ARGUMENT;
  if (c->width <= 0 || c->height <= 0) return VEP_E_ARGUMENT;
  if ((c->width & 1) || (c->height & 1)) return VEP_E_ARGUMENT;
  if (c->bitrate <= 0 || c->keyframe_interval_ms <= 0) return VEP_E_ARGUMENT;
  if (c->frame_rate <= 0 || c->timescale <= 0 || c->slots <= 0) {
    return VEP_E_ARGUMENT;
  }
  if (c->codec < VEP_CODEC_H264 || c->codec > VEP_CODEC_HEVC) {
    return VEP_E_ARGUMENT;
  }
  if (c->profile < VEP_PROFILE_BASELINE || c->profile > VEP_PROFILE_HIGH) {
    return VEP_E_ARGUMENT;
  }
  if (c->color < VEP_COLOR_BT709 || c->color > VEP_COLOR_BT601) {
    return VEP_E_ARGUMENT;
  }
  if (c->container < VEP_CONTAINER_MP4 || c->container > VEP_CONTAINER_MOV) {
    return VEP_E_ARGUMENT;
  }
  if (c->alpha != 0 && c->alpha != 1) return VEP_E_ARGUMENT;
  if (c->audio_sample_rate < 0) return VEP_E_ARGUMENT;
  if (c->audio_sample_rate > 0 &&
      (c->audio_channels < 1 || c->audio_channels > 2 ||
       c->audio_bitrate <= 0)) {
    return VEP_E_ARGUMENT;
  }
  return VEP_OK;
}

int64_t vep_frame_ticks(const vep_config* c) {
  int64_t ticks = c->timescale / c->frame_rate;
  return ticks > 0 ? ticks : 1;
}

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
