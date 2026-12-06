// C ABI of video_encoder_plus.
//
// One encoder writes one file. Dart opens it, appends RGBA frames with a
// presentation time, then finishes or cancels it. `vep_encoder_append`
// only copies the frame into a free slot and queues it: encoding runs
// on the encoder's own thread, which reports back through the callback.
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
#define VEP_ABI_VERSION 2
VEP_EXPORT int32_t vep_abi_version(void);

// Name of the native backend compiled in: "apple", "android", "generic".
VEP_EXPORT const char* vep_backend(void);

// 1 if a H.264 encoder session of width x height can be created now,
// 0 if not, negative on a backend without encoders.
VEP_EXPORT int32_t vep_h264_probe(int32_t width, int32_t height);

// ---- Result codes -------------------------------------------------------

enum {
  VEP_OK = 0,
  VEP_E_ARGUMENT = 1,     // bad config or call
  VEP_E_UNSUPPORTED = 2,  // setting or platform this backend cannot do
  VEP_E_BUSY = 3,         // no free slot: wait for VEP_EVENT_SLOT_FREE
  VEP_E_STATE = 4,        // finished, cancelled or failed already
  VEP_E_IO = 5,           // cannot create or write the file
  VEP_E_ENCODER = 6,      // the platform encoder failed
};

// ---- Settings -----------------------------------------------------------

enum { VEP_CODEC_H264 = 0, VEP_CODEC_HEVC = 1 };
enum { VEP_PROFILE_BASELINE = 0, VEP_PROFILE_MAIN = 1, VEP_PROFILE_HIGH = 2 };
enum { VEP_COLOR_BT709 = 0, VEP_COLOR_BT601 = 1 };
enum { VEP_CONTAINER_MP4 = 0, VEP_CONTAINER_MOV = 1 };

typedef struct vep_config {
  int32_t width;   // even, > 0
  int32_t height;  // even, > 0
  int32_t codec;
  int32_t profile;
  int32_t color;
  int32_t container;
  int64_t bitrate;              // bits per second
  int32_t keyframe_interval_ms; // longest gap between keyframes
  int32_t frame_rate;           // nominal frames per second (hint)
  int32_t timescale;            // ticks per second of every pts
  int32_t slots;                // frames that may wait for the encoder
} vep_config;

// ---- Events -------------------------------------------------------------

enum {
  VEP_EVENT_SLOT_FREE = 1,  // value: free slots now
  VEP_EVENT_FINISHED = 2,   // terminal: file complete
  VEP_EVENT_CANCELLED = 3,  // terminal: file deleted
  VEP_EVENT_FAILED = 4,     // terminal: code says why, file deleted
};

// Called on the encoder's thread. After a terminal event the encoder
// never calls again; the caller then destroys it.
typedef void (*vep_callback)(int64_t user, int32_t event, int32_t code,
                             int64_t value);

typedef struct vep_encoder vep_encoder;

// Opens an encoder writing to path (replaced if it exists). On failure
// returns NULL and, when out_code is not NULL, stores the reason.
VEP_EXPORT vep_encoder* vep_encoder_open(const char* path,
                                         const vep_config* config,
                                         int64_t user, vep_callback callback,
                                         int32_t* out_code);

// Copies a tightly packed width*height*4 RGBA frame shown at pts ticks
// (strictly increasing) into a free slot and queues it. Never blocks.
VEP_EXPORT int32_t vep_encoder_append(vep_encoder* encoder,
                                      const uint8_t* rgba, int64_t pts);

// Free slots now.
VEP_EXPORT int32_t vep_encoder_free_slots(vep_encoder* encoder);

// Ends the video at end_pts ticks, holding the last frame until then
// (end_pts <= last pts: the last frame lasts one nominal frame). Async:
// reports VEP_EVENT_FINISHED or VEP_EVENT_FAILED.
VEP_EXPORT int32_t vep_encoder_finish(vep_encoder* encoder, int64_t end_pts);

// Drops the video and its file. Async: reports VEP_EVENT_CANCELLED unless
// a terminal event was already reported.
VEP_EXPORT void vep_encoder_cancel(vep_encoder* encoder);

// Frees the encoder. With a terminal event already reported: immediate.
// Otherwise (e.g. Dart isolate gone) the encoder is cancelled without
// calling back, then freed.
VEP_EXPORT void vep_encoder_destroy(vep_encoder* encoder);

// Message of the last failure, or "" (owned by the encoder).
VEP_EXPORT const char* vep_encoder_error(vep_encoder* encoder);

// ---- Benchmark helpers ----------------------------------------------------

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
