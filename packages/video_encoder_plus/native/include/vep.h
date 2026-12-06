// C ABI of video_encoder_plus. Phase 0 probe: just enough to prove the
// build hook links each platform's media frameworks and to measure the
// cost of handing an RGBA frame from Dart to native memory.
#ifndef VEP_H
#define VEP_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#if defined(_WIN32)
#define VEP_EXPORT __declspec(dllexport)
#else
#define VEP_EXPORT __attribute__((visibility("default"))) __attribute__((used))
#endif

// Version of this C ABI; Dart checks it at load.
VEP_EXPORT int32_t vep_abi_version(void);

// Name of the native backend compiled in, e.g. "apple" or "android".
VEP_EXPORT const char* vep_backend(void);

// 1 if a H.264 encoder session of width x height can be created now,
// 0 if not, negative on a backend without encoders.
VEP_EXPORT int32_t vep_h264_probe(int32_t width, int32_t height);

// Native frame buffer, aligned for SIMD. Free with vep_buffer_free.
VEP_EXPORT uint8_t* vep_buffer_alloc(int64_t size);
VEP_EXPORT void vep_buffer_free(uint8_t* buffer);

// Copies a tightly packed RGBA frame into dst as BGRA, rows of
// dst_stride bytes. Returns 0 on success.
VEP_EXPORT int32_t vep_rgba_to_bgra(const uint8_t* src, uint8_t* dst,
                                    int32_t width, int32_t height,
                                    int32_t dst_stride);

// Plain copy of size bytes, the floor for any handoff.
VEP_EXPORT void vep_copy(const uint8_t* src, uint8_t* dst, int64_t size);

#ifdef __cplusplus
}
#endif

#endif  // VEP_H
