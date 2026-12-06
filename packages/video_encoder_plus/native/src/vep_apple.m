// Apple backend (iOS, macOS): AVAssetWriter fed with BGRA pixel buffers.
//
// vep_encoder_append runs on the caller's thread: it takes a pixel buffer
// from the encoder's pool, copies the RGBA frame into it as BGRA with
// vImage and queues it. Everything else runs on one serial queue per
// encoder, which also makes every callback, so a terminal event is
// always the last one.
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <VideoToolbox/VideoToolbox.h>
#include <stdatomic.h>
#include <unistd.h>

#include "vep_internal.h"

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

typedef NS_ENUM(int, VEPState) {
  VEPStateOpen = 0,
  VEPStateFinishing = 1,
  VEPStateCancelling = 2,
  VEPStateDone = 3,  // terminal event reported (or abandoned)
};

@interface VEPEncoder : NSObject {
 @public
  atomic_int _state;
  atomic_int _inFlight;
  atomic_bool _abandoned;
  vep_config _config;
  int64_t _user;
  vep_callback _callback;
  CVPixelBufferPoolRef _pool;
  // Caller thread only.
  int64_t _lastQueuedPts;
  BOOL _hasQueuedFrame;
  // Queue only.
  int64_t _lastWrittenPts;
  BOOL _hasWrittenFrame;
  int64_t _lastDelta;  // pts gap before the last frame, 0 if none
  CVPixelBufferRef _lastBuffer;  // retained, to repeat at the end
  char _error[256];
}
@property(nonatomic, copy) NSString* path;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) AVAssetWriter* writer;
@property(nonatomic, strong) AVAssetWriterInput* input;
@property(nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor* adaptor;
@end

@implementation VEPEncoder

- (instancetype)init {
  if ((self = [super init])) {
    atomic_init(&_state, VEPStateOpen);
    atomic_init(&_inFlight, 0);
    atomic_init(&_abandoned, false);
  }
  return self;
}

- (void)dealloc {
  if (_lastBuffer != NULL) CVPixelBufferRelease(_lastBuffer);
  if (_pool != NULL) CVPixelBufferPoolRelease(_pool);
}

// Queue only. Reports a terminal event exactly once.
- (void)terminate:(int32_t)event code:(int32_t)code {
  if (atomic_load(&_state) == VEPStateDone) return;
  atomic_store(&_state, VEPStateDone);
  if (event != VEP_EVENT_FINISHED) {
    if (self.writer.status == AVAssetWriterStatusWriting) {
      [self.writer cancelWriting];
    }
    [[NSFileManager defaultManager] removeItemAtPath:self.path error:nil];
  }
  self.input = nil;
  self.adaptor = nil;
  self.writer = nil;
  if (_lastBuffer != NULL) {
    CVPixelBufferRelease(_lastBuffer);
    _lastBuffer = NULL;
  }
  if (!atomic_load(&_abandoned)) _callback(_user, event, code, 0);
}

- (void)fail:(int32_t)code message:(NSString*)message {
  strlcpy(_error, message.UTF8String ?: "", sizeof(_error));
  [self terminate:VEP_EVENT_FAILED code:code];
}

// Queue only.
- (void)write:(CVPixelBufferRef)buffer pts:(int64_t)pts {
  if (atomic_load(&_state) == VEPStateDone) return;
  int waited = 0;
  while (!self.input.isReadyForMoreMediaData) {
    if (self.writer.status == AVAssetWriterStatusFailed) break;
    if (++waited > 10000) {  // 10 s
      [self fail:VEP_E_ENCODER message:@"encoder stalled"];
      return;
    }
    usleep(1000);
  }
  CMTime time = CMTimeMake(pts, _config.timescale);
  if (self.writer.status != AVAssetWriterStatusWriting ||
      ![self.adaptor appendPixelBuffer:buffer withPresentationTime:time]) {
    NSString* reason =
        self.writer.error.localizedDescription ?: @"cannot append frame";
    [self fail:VEP_E_ENCODER message:reason];
    return;
  }
  _lastDelta = _hasWrittenFrame ? pts - _lastWrittenPts : 0;
  _lastWrittenPts = pts;
  _hasWrittenFrame = YES;
  if (_lastBuffer != buffer) {
    CVPixelBufferRetain(buffer);
    if (_lastBuffer != NULL) CVPixelBufferRelease(_lastBuffer);
    _lastBuffer = buffer;
  }
}

// Queue only.
- (void)finishAt:(int64_t)endPts {
  if (atomic_load(&_state) != VEPStateFinishing) return;
  if (!_hasWrittenFrame) {
    [self fail:VEP_E_ARGUMENT message:@"no frames were written"];
    return;
  }
  int64_t end = endPts > _lastWrittenPts
                    ? endPts
                    : _lastWrittenPts + vep_frame_ticks(&_config);
  // The writer gives the last frame the length of the gap before it,
  // whatever the session's end time. To hold it until `end`, repeat it
  // halfway through the remaining time: both copies then last half of
  // it, and the file ends exactly at `end`.
  int64_t gap = end - _lastWrittenPts;
  if (gap != _lastDelta && gap >= 2) {
    CVPixelBufferRef last = CVPixelBufferRetain(_lastBuffer);
    [self write:last pts:_lastWrittenPts + gap / 2];
    CVPixelBufferRelease(last);
    if (atomic_load(&_state) == VEPStateDone) return;
  }
  [self.input markAsFinished];
  [self.writer endSessionAtSourceTime:CMTimeMake(end, _config.timescale)];
  AVAssetWriter* writer = self.writer;
  [writer finishWritingWithCompletionHandler:^{
    dispatch_async(self.queue, ^{
      if (writer.status == AVAssetWriterStatusCompleted) {
        [self terminate:VEP_EVENT_FINISHED code:VEP_OK];
      } else {
        NSString* reason =
            writer.error.localizedDescription ?: @"cannot finish the file";
        [self fail:VEP_E_ENCODER message:reason];
      }
    });
  }];
}

@end

struct vep_encoder {
  void* impl;  // VEPEncoder, retained
};

static VEPEncoder* impl_of(vep_encoder* encoder) {
  return (__bridge VEPEncoder*)encoder->impl;
}

static NSDictionary* color_properties(int32_t color) {
  if (color == VEP_COLOR_BT601) {
    return @{
      AVVideoColorPrimariesKey : AVVideoColorPrimaries_SMPTE_C,
      AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
      AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_601_4,
    };
  }
  return @{
    AVVideoColorPrimariesKey : AVVideoColorPrimaries_ITU_R_709_2,
    AVVideoTransferFunctionKey : AVVideoTransferFunction_ITU_R_709_2,
    AVVideoYCbCrMatrixKey : AVVideoYCbCrMatrix_ITU_R_709_2,
  };
}

// Returns VEP_OK and fills settings, or VEP_E_UNSUPPORTED.
static int32_t output_settings(const vep_config* c, NSDictionary** out) {
  NSString* codec;
  NSString* profile;
  // Alpha: HEVC with alpha, which only QuickTime files carry.
  if (c->alpha && (c->codec != VEP_CODEC_HEVC ||
                   c->container != VEP_CONTAINER_MOV)) {
    return VEP_E_UNSUPPORTED;
  }
  if (c->codec == VEP_CODEC_HEVC) {
    if (c->profile == VEP_PROFILE_BASELINE) return VEP_E_UNSUPPORTED;
    codec = c->alpha ? AVVideoCodecTypeHEVCWithAlpha : AVVideoCodecTypeHEVC;
    profile = (__bridge NSString*)kVTProfileLevel_HEVC_Main_AutoLevel;
  } else {
    codec = AVVideoCodecTypeH264;
    switch (c->profile) {
      case VEP_PROFILE_BASELINE:
        profile = AVVideoProfileLevelH264BaselineAutoLevel;
        break;
      case VEP_PROFILE_MAIN:
        profile = AVVideoProfileLevelH264MainAutoLevel;
        break;
      default:
        profile = AVVideoProfileLevelH264HighAutoLevel;
        break;
    }
  }
  double interval = c->keyframe_interval_ms / 1000.0;
  NSInteger keyframeFrames = (NSInteger)(interval * c->frame_rate);
  if (keyframeFrames < 1) keyframeFrames = 1;
  *out = @{
    AVVideoCodecKey : codec,
    AVVideoWidthKey : @(c->width),
    AVVideoHeightKey : @(c->height),
    AVVideoColorPropertiesKey : color_properties(c->color),
    AVVideoCompressionPropertiesKey : @{
      AVVideoAverageBitRateKey : @(c->bitrate),
      AVVideoProfileLevelKey : profile,
      AVVideoExpectedSourceFrameRateKey : @(c->frame_rate),
      AVVideoMaxKeyFrameIntervalKey : @(keyframeFrames),
      AVVideoMaxKeyFrameIntervalDurationKey : @(interval),
    },
  };
  return VEP_OK;
}

static CVPixelBufferPoolRef create_pool(const vep_config* c) {
  NSDictionary* poolAttributes = @{
    (id)kCVPixelBufferPoolMinimumBufferCountKey : @(c->slots + 2),
  };
  NSDictionary* bufferAttributes = @{
    (id)kCVPixelBufferPixelFormatTypeKey : @(kCVPixelFormatType_32BGRA),
    (id)kCVPixelBufferWidthKey : @(c->width),
    (id)kCVPixelBufferHeightKey : @(c->height),
    (id)kCVPixelBufferIOSurfacePropertiesKey : @{},
  };
  CVPixelBufferPoolRef pool = NULL;
  CVReturn status = CVPixelBufferPoolCreate(
      kCFAllocatorDefault, (__bridge CFDictionaryRef)poolAttributes,
      (__bridge CFDictionaryRef)bufferAttributes, &pool);
  return status == kCVReturnSuccess ? pool : NULL;
}

static vep_encoder* refuse(int32_t* out_code, int32_t code) {
  if (out_code != NULL) *out_code = code;
  return NULL;
}

vep_encoder* vep_encoder_open(const char* path, const vep_config* config,
                              const char* audio_path, int64_t user,
                              vep_callback callback, int32_t* out_code) {
  @autoreleasepool {
    int32_t code = vep_check_config(config);
    if (code == VEP_OK && (path == NULL || callback == NULL)) {
      code = VEP_E_ARGUMENT;
    }
    if (code == VEP_OK && audio_path != NULL && config->audio_sample_rate > 0) {
      code = VEP_E_ARGUMENT;  // one audio source
    }
    // TODO(audio): not wired yet.
    if (code == VEP_OK && (audio_path != NULL || config->audio_sample_rate > 0)) {
      code = VEP_E_UNSUPPORTED;
    }
    NSDictionary* settings = nil;
    if (code == VEP_OK) code = output_settings(config, &settings);
    if (code != VEP_OK) return refuse(out_code, code);

    VEPEncoder* impl = [[VEPEncoder alloc] init];
    impl->_config = *config;
    impl->_user = user;
    impl->_callback = callback;
    impl.path = [NSString stringWithUTF8String:path];
    impl.queue = dispatch_queue_create("video_encoder_plus.encoder",
                                       DISPATCH_QUEUE_SERIAL);

    NSURL* url = [NSURL fileURLWithPath:impl.path];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    AVFileType type = config->container == VEP_CONTAINER_MOV
                          ? AVFileTypeQuickTimeMovie
                          : AVFileTypeMPEG4;
    NSError* error = nil;
    AVAssetWriter* writer = [[AVAssetWriter alloc] initWithURL:url
                                                      fileType:type
                                                         error:&error];
    if (writer == nil) return refuse(out_code, VEP_E_IO);
    if (![writer canApplyOutputSettings:settings
                           forMediaType:AVMediaTypeVideo]) {
      return refuse(out_code, VEP_E_UNSUPPORTED);
    }
    AVAssetWriterInput* input =
        [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                           outputSettings:settings];
    // Frames are made offline, not captured live: wait for the encoder
    // instead of letting it drop or fail on late frames.
    input.expectsMediaDataInRealTime = NO;
    if (![writer canAddInput:input]) return refuse(out_code, VEP_E_UNSUPPORTED);
    [writer addInput:input];
    AVAssetWriterInputPixelBufferAdaptor* adaptor =
        [AVAssetWriterInputPixelBufferAdaptor
            assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                       sourcePixelBufferAttributes:nil];
    impl->_pool = create_pool(config);
    if (impl->_pool == NULL || ![writer startWriting]) {
      [writer cancelWriting];
      [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
      return refuse(out_code, VEP_E_ENCODER);
    }
    [writer startSessionAtSourceTime:kCMTimeZero];
    impl.writer = writer;
    impl.input = input;
    impl.adaptor = adaptor;

    vep_encoder* encoder = calloc(1, sizeof(vep_encoder));
    encoder->impl = (__bridge_retained void*)impl;
    if (out_code != NULL) *out_code = VEP_OK;
    return encoder;
  }
}

static void tag_buffer(CVPixelBufferRef buffer, const vep_config* c) {
  int32_t color = c->color;
  // Flutter reads pixels back premultiplied: say so, so the encoder does
  // not premultiply them again.
  if (c->alpha) {
    CVBufferSetAttachment(buffer, kCVImageBufferAlphaChannelModeKey,
                          kCVImageBufferAlphaChannelMode_PremultipliedAlpha,
                          kCVAttachmentMode_ShouldPropagate);
  }
  CVBufferSetAttachment(buffer, kCVImageBufferColorPrimariesKey,
                        color == VEP_COLOR_BT601
                            ? kCVImageBufferColorPrimaries_SMPTE_C
                            : kCVImageBufferColorPrimaries_ITU_R_709_2,
                        kCVAttachmentMode_ShouldPropagate);
  CVBufferSetAttachment(buffer, kCVImageBufferTransferFunctionKey,
                        kCVImageBufferTransferFunction_ITU_R_709_2,
                        kCVAttachmentMode_ShouldPropagate);
}

int32_t vep_encoder_append(vep_encoder* encoder, const uint8_t* rgba,
                           int64_t pts) {
  if (encoder == NULL || rgba == NULL) return VEP_E_ARGUMENT;
  VEPEncoder* impl = impl_of(encoder);
  if (atomic_load(&impl->_state) != VEPStateOpen) return VEP_E_STATE;
  if (pts < 0 || (impl->_hasQueuedFrame && pts <= impl->_lastQueuedPts)) {
    return VEP_E_ARGUMENT;
  }
  int32_t slots = impl->_config.slots;
  if (atomic_load(&impl->_inFlight) >= slots) return VEP_E_BUSY;

  CVPixelBufferRef buffer = NULL;
  if (CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, impl->_pool,
                                         &buffer) != kCVReturnSuccess) {
    return VEP_E_ENCODER;
  }
  CVPixelBufferLockBaseAddress(buffer, 0);
  int32_t copied = vep_rgba_to_bgra(
      rgba, CVPixelBufferGetBaseAddress(buffer), impl->_config.width,
      impl->_config.height, (int32_t)CVPixelBufferGetBytesPerRow(buffer));
  CVPixelBufferUnlockBaseAddress(buffer, 0);
  if (copied != 0) {
    CVPixelBufferRelease(buffer);
    return VEP_E_ENCODER;
  }
  tag_buffer(buffer, &impl->_config);

  impl->_lastQueuedPts = pts;
  impl->_hasQueuedFrame = YES;
  atomic_fetch_add(&impl->_inFlight, 1);
  dispatch_async(impl.queue, ^{
    @autoreleasepool {
      [impl write:buffer pts:pts];
      CVPixelBufferRelease(buffer);
      int left = atomic_fetch_sub(&impl->_inFlight, 1) - 1;
      if (atomic_load(&impl->_state) != VEPStateDone &&
          !atomic_load(&impl->_abandoned)) {
        impl->_callback(impl->_user, VEP_EVENT_SLOT_FREE, VEP_OK,
                        slots - left);
      }
    }
  });
  return VEP_OK;
}

void vep_encoder_output_size(vep_encoder* encoder, int32_t* width,
                             int32_t* height) {
  int32_t w = 0, h = 0;
  if (encoder != NULL) {
    VEPEncoder* impl = impl_of(encoder);
    w = impl->_config.width;
    h = impl->_config.height;
  }
  if (width != NULL) *width = w;
  if (height != NULL) *height = h;
}

int32_t vep_encoder_append_audio(vep_encoder* encoder, const int16_t* pcm,
                                 int32_t frames) {
  (void)pcm;
  (void)frames;
  if (encoder == NULL) return VEP_E_ARGUMENT;
  return VEP_E_UNSUPPORTED;  // TODO(audio)
}

int32_t vep_encoder_free_slots(vep_encoder* encoder) {
  if (encoder == NULL) return 0;
  VEPEncoder* impl = impl_of(encoder);
  return impl->_config.slots - atomic_load(&impl->_inFlight);
}

int32_t vep_encoder_finish(vep_encoder* encoder, int64_t end_pts) {
  if (encoder == NULL) return VEP_E_ARGUMENT;
  VEPEncoder* impl = impl_of(encoder);
  int expected = VEPStateOpen;
  if (!atomic_compare_exchange_strong(&impl->_state, &expected,
                                      VEPStateFinishing)) {
    return VEP_E_STATE;
  }
  dispatch_async(impl.queue, ^{
    @autoreleasepool {
      [impl finishAt:end_pts];
    }
  });
  return VEP_OK;
}

static void cancel_impl(VEPEncoder* impl) {
  int state = atomic_load(&impl->_state);
  if (state == VEPStateDone || state == VEPStateCancelling) return;
  atomic_store(&impl->_state, VEPStateCancelling);
  dispatch_async(impl.queue, ^{
    @autoreleasepool {
      [impl terminate:VEP_EVENT_CANCELLED code:VEP_OK];
    }
  });
}

void vep_encoder_cancel(vep_encoder* encoder) {
  if (encoder == NULL) return;
  cancel_impl(impl_of(encoder));
}

void vep_encoder_destroy(vep_encoder* encoder) {
  if (encoder == NULL) return;
  VEPEncoder* impl = (__bridge_transfer VEPEncoder*)encoder->impl;
  encoder->impl = NULL;
  free(encoder);
  if (atomic_load(&impl->_state) != VEPStateDone) {
    // Nobody listens any more (e.g. the Dart isolate is gone): drop the
    // file without calling back. Queued blocks keep impl alive.
    atomic_store(&impl->_abandoned, true);
    atomic_store(&impl->_state, VEPStateCancelling);
    dispatch_async(impl.queue, ^{
      @autoreleasepool {
        [impl terminate:VEP_EVENT_CANCELLED code:VEP_OK];
      }
    });
  }
}

const char* vep_encoder_error(vep_encoder* encoder) {
  if (encoder == NULL || encoder->impl == NULL) return "";
  return impl_of(encoder)->_error;
}
