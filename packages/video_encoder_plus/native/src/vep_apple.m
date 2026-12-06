// Apple backend (iOS, macOS): VideoToolbox, Accelerate.
#import <Accelerate/Accelerate.h>
#import <CoreMedia/CoreMedia.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>

#include "vep.h"

const char* vep_backend(void) { return "apple"; }

int32_t vep_h264_probe(int32_t width, int32_t height) {
  @autoreleasepool {
    VTCompressionSessionRef session = NULL;
    OSStatus status = VTCompressionSessionCreate(
        kCFAllocatorDefault, width, height, kCMVideoCodecType_H264, NULL,
        NULL, NULL, NULL, NULL, &session);
    if (status != noErr || session == NULL) return 0;
    VTCompressionSessionInvalidate(session);
    CFRelease(session);
    return 1;
  }
}

int32_t vep_rgba_to_bgra(const uint8_t* src, uint8_t* dst, int32_t width,
                         int32_t height, int32_t dst_stride) {
  vImage_Buffer in = {
      .data = (void*)src,
      .height = (vImagePixelCount)height,
      .width = (vImagePixelCount)width,
      .rowBytes = (size_t)width * 4,
  };
  vImage_Buffer out = {
      .data = dst,
      .height = (vImagePixelCount)height,
      .width = (vImagePixelCount)width,
      .rowBytes = (size_t)dst_stride,
  };
  const uint8_t map[4] = {2, 1, 0, 3};
  vImage_Error error =
      vImagePermuteChannels_ARGB8888(&in, &out, map, kvImageNoFlags);
  return error == kvImageNoError ? 0 : (int32_t)error;
}
