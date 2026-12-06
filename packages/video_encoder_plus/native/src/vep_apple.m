// Apple backend (iOS, macOS): AVAssetWriter fed with BGRA pixel buffers.
//
// vep_encoder_append runs on the caller's thread: it takes a pixel buffer
// from the encoder's pool, copies the RGBA frame into it as BGRA with
// vImage and queues it. Everything else runs on one serial queue per
// encoder, which also makes every callback, so a terminal event is
// always the last one.
//
// Audio (PCM to AAC, or the track of a file) is written on the same
// queue, at most a second ahead of the video: AVAssetWriter interleaves
// its inputs and would stall an input that runs too far ahead. When the
// video is finished, the rest of the audio up to the end is written.
#import <AVFoundation/AVFoundation.h>
#import <Accelerate/Accelerate.h>
#import <CoreMedia/CoreMedia.h>
#import <CoreVideo/CoreVideo.h>
#import <Foundation/Foundation.h>
#import <ImageIO/ImageIO.h>
#import <VideoToolbox/VideoToolbox.h>
#include <os/lock.h>
#include <stdatomic.h>
#include <unistd.h>

#include "vep_internal.h"

const char* vep_backend(void) { return "apple"; }

int32_t vep_h264_probe(int32_t width, int32_t height) {
  if (width <= 0 || height <= 0 || width > VEP_MAX_DIMENSION ||
      height > VEP_MAX_DIMENSION) {
    return 0;
  }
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
  // Under _notifyLock: set by vep_encoder_destroy, after which the
  // callback (a Dart NativeCallable that may be closed) is never called.
  os_unfair_lock _notifyLock;
  bool _abandoned;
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
  int32_t _framesWritten;
  // Audio, queue only. PCM: samples received and not yet written, from
  // _pcmOffset bytes in. File: the next sample read, not yet written.
  NSMutableData* _pcm;
  NSUInteger _pcmOffset;
  int64_t _pcmWritten;  // frames handed to the writer
  CMAudioFormatDescriptionRef _pcmFormat;
  CMSampleBufferRef _fileSample;
  BOOL _audioDone;
  char _error[256];
}
@property(nonatomic, copy) NSString* path;
@property(nonatomic, strong) dispatch_queue_t queue;
@property(nonatomic, strong) AVAssetWriter* writer;
@property(nonatomic, strong) AVAssetWriterInput* input;
@property(nonatomic, strong) AVAssetWriterInputPixelBufferAdaptor* adaptor;
@property(nonatomic, strong) AVAssetWriterInput* audioInput;
@property(nonatomic, strong) AVAssetReader* audioReader;
@property(nonatomic, strong) AVAssetReaderOutput* audioOutput;
@end

@implementation VEPEncoder

- (instancetype)init {
  if ((self = [super init])) {
    atomic_init(&_state, VEPStateOpen);
    atomic_init(&_inFlight, 0);
    _notifyLock = OS_UNFAIR_LOCK_INIT;
    _abandoned = false;
  }
  return self;
}

- (void)dealloc {
  if (_lastBuffer != NULL) CVPixelBufferRelease(_lastBuffer);
  if (_pool != NULL) CVPixelBufferPoolRelease(_pool);
  if (_pcmFormat != NULL) CFRelease(_pcmFormat);
  if (_fileSample != NULL) CFRelease(_fileSample);
}

// Calls back unless the encoder was abandoned. The check and the call are
// one step under the lock, so destroy cannot slip between them.
- (void)notify:(int32_t)event code:(int32_t)code value:(int64_t)value {
  os_unfair_lock_lock(&_notifyLock);
  if (!_abandoned) _callback(_user, event, code, value);
  os_unfair_lock_unlock(&_notifyLock);
}

- (void)abandon {
  os_unfair_lock_lock(&_notifyLock);
  _abandoned = true;
  os_unfair_lock_unlock(&_notifyLock);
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
  [self.audioReader cancelReading];
  self.audioReader = nil;
  self.audioOutput = nil;
  self.audioInput = nil;
  _pcm = nil;
  if (_fileSample != NULL) {
    CFRelease(_fileSample);
    _fileSample = NULL;
  }
  self.writer = nil;
  if (_lastBuffer != NULL) {
    CVPixelBufferRelease(_lastBuffer);
    _lastBuffer = NULL;
  }
  [self notify:event code:code value:0];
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
  if (_config.test_fail_frame > 0 &&
      ++_framesWritten == _config.test_fail_frame) {
    [self fail:VEP_E_ENCODER message:@"failure forced by test_fail_frame"];
    return;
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
  [self pumpAudioUntil:CMTimeMake(pts + _config.timescale, _config.timescale)
                  wait:NO];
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
  // The video is complete: the writer now takes the rest of the audio
  // up to the end, which drops what lies past it.
  CMTime endTime = CMTimeMake(end, _config.timescale);
  // A PCM track never fed: silence as long as the video (as on Android),
  // not a track without samples, which the writer leaves out. Made a
  // second at a time, so a long video does not allocate it all at once.
  if (_config.audio_sample_rate > 0 && _pcmWritten == 0 &&
      _pcm.length == _pcmOffset) {
    int64_t frames = CMTimeConvertScale(endTime, _config.audio_sample_rate,
                                        kCMTimeRoundingMethod_RoundAwayFromZero)
                         .value;
    NSUInteger frameBytes = (NSUInteger)_config.audio_channels * 2;
    while (frames > 0 && atomic_load(&_state) != VEPStateDone) {
      int64_t chunk = MIN(frames, (int64_t)_config.audio_sample_rate);
      [_pcm increaseLengthBy:(NSUInteger)chunk * frameBytes];
      frames -= chunk;
      [self pumpAudioUntil:endTime wait:YES];
    }
  }
  [self pumpAudioUntil:endTime wait:YES];
  if (atomic_load(&_state) == VEPStateDone) return;
  [self.audioInput markAsFinished];
  [self.writer endSessionAtSourceTime:endTime];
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

// Queue only. Waits for the audio input to take more; NO when it should
// not wait (or failed: then the encoder is terminated).
- (BOOL)audioReady:(BOOL)wait {
  int waited = 0;
  while (!self.audioInput.isReadyForMoreMediaData) {
    if (!wait || self.writer.status == AVAssetWriterStatusFailed) {
      if (self.writer.status == AVAssetWriterStatusFailed) {
        [self fail:VEP_E_ENCODER
            message:self.writer.error.localizedDescription ?: @"audio failed"];
      }
      return NO;
    }
    if (++waited > 10000) {  // 10 s
      [self fail:VEP_E_ENCODER message:@"audio encoder stalled"];
      return NO;
    }
    usleep(1000);
  }
  return YES;
}

// Queue only. Writes the audio that starts before limit: PCM received so
// far, or the file's samples. With wait, waits for the writer; without,
// stops when the writer wants video first.
- (void)pumpAudioUntil:(CMTime)limit wait:(BOOL)wait {
  if (self.audioInput == nil || _audioDone) return;
  if (_pcm != nil) {
    [self pumpPcmUntil:limit wait:wait];
  } else {
    [self pumpFileUntil:limit wait:wait];
  }
}

- (void)pumpPcmUntil:(CMTime)limit wait:(BOOL)wait {
  int32_t rate = _config.audio_sample_rate;
  NSUInteger frameBytes = (NSUInteger)_config.audio_channels * 2;
  // Frames before limit, in the sample rate's ticks.
  int64_t limitFrames = CMTimeConvertScale(limit, rate,
                                           kCMTimeRoundingMethod_RoundAwayFromZero)
                            .value;
  while (atomic_load(&_state) != VEPStateDone) {
    int64_t pending = (int64_t)((_pcm.length - _pcmOffset) / frameBytes);
    int64_t frames = MIN(pending, MIN(4096, limitFrames - _pcmWritten));
    if (frames <= 0) break;
    if (![self audioReady:wait]) return;
    CMSampleBufferRef sample = NULL;
    size_t bytes = (size_t)(frames * (int64_t)frameBytes);
    CMBlockBufferRef block = NULL;
    OSStatus status = CMBlockBufferCreateWithMemoryBlock(
        kCFAllocatorDefault, NULL, bytes, kCFAllocatorDefault, NULL, 0, bytes,
        kCMBlockBufferAssureMemoryNowFlag, &block);
    if (status == noErr) {
      status = CMBlockBufferReplaceDataBytes(
          (const uint8_t*)_pcm.bytes + _pcmOffset, block, 0, bytes);
    }
    if (status == noErr) {
      status = CMAudioSampleBufferCreateReadyWithPacketDescriptions(
          kCFAllocatorDefault, block, _pcmFormat, (CMItemCount)frames,
          CMTimeMake(_pcmWritten, rate), NULL, &sample);
    }
    if (block != NULL) CFRelease(block);
    BOOL appended = status == noErr && [self.audioInput appendSampleBuffer:sample];
    if (sample != NULL) CFRelease(sample);
    if (!appended) {
      [self fail:VEP_E_ENCODER
          message:self.writer.error.localizedDescription ?: @"cannot append audio"];
      return;
    }
    _pcmWritten += frames;
    _pcmOffset += bytes;
  }
  // Drop consumed bytes now and then, not on every chunk.
  if (_pcmOffset > (1u << 20)) {
    [_pcm replaceBytesInRange:NSMakeRange(0, _pcmOffset) withBytes:NULL length:0];
    _pcmOffset = 0;
  }
}

- (void)pumpFileUntil:(CMTime)limit wait:(BOOL)wait {
  while (atomic_load(&_state) != VEPStateDone) {
    if (_fileSample == NULL) {
      _fileSample = [self.audioOutput copyNextSampleBuffer];
      if (_fileSample == NULL) {  // end of the file's track
        _audioDone = YES;
        return;
      }
    }
    CMTime time = CMSampleBufferGetPresentationTimeStamp(_fileSample);
    if (CMTimeCompare(time, limit) >= 0) return;
    if (![self audioReady:wait]) return;
    if (![self.audioInput appendSampleBuffer:_fileSample]) {
      [self fail:VEP_E_ENCODER
          message:self.writer.error.localizedDescription ?: @"cannot append audio"];
      return;
    }
    CFRelease(_fileSample);
    _fileSample = NULL;
  }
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

static vep_encoder* refuse(int32_t* out_code, char* out_error,
                           int32_t capacity, int32_t code,
                           const char* message) {
  if (out_code != NULL) *out_code = code;
  vep_set_message(out_error, capacity, message);
  return NULL;
}

static NSDictionary* aac_settings(double rate, int channels, int64_t bitrate) {
  return @{
    AVFormatIDKey : @(kAudioFormatMPEG4AAC),
    AVSampleRateKey : @(rate),
    AVNumberOfChannelsKey : @(channels),
    AVEncoderBitRateKey : @(bitrate),
  };
}

// The audio source, prepared before anything touches the output path.
typedef struct audio_source {
  BOOL present;
  NSDictionary* settings;  // AAC output settings; nil: copy as is
  CMFormatDescriptionRef hint;  // the copied track's format (not owned)
  AVAssetReader* reader;
  AVAssetReaderOutput* output;
  AVAssetTrack* track;  // keeps hint alive
} audio_source;

static NSArray<AVAssetTrack*>* audio_tracks(AVURLAsset* asset, BOOL* timedOut) {
  *timedOut = NO;
  if (@available(macOS 12.0, iOS 15.0, *)) {
    __block NSArray<AVAssetTrack*>* tracks = nil;
    dispatch_semaphore_t loaded = dispatch_semaphore_create(0);
    [asset loadTracksWithMediaType:AVMediaTypeAudio
                 completionHandler:^(NSArray<AVAssetTrack*>* found, NSError* e) {
                   tracks = found;
                   dispatch_semaphore_signal(loaded);
                 }];
    // A local file loads in milliseconds; do not hang the caller forever
    // on one that never answers.
    if (dispatch_semaphore_wait(
            loaded, dispatch_time(DISPATCH_TIME_NOW, 10 * NSEC_PER_SEC)) != 0) {
      *timedOut = YES;
      return nil;
    }
    return tracks;
  } else {
#pragma clang diagnostic push
#pragma clang diagnostic ignored "-Wdeprecated-declarations"
    return [asset tracksWithMediaType:AVMediaTypeAudio];
#pragma clang diagnostic pop
  }
}

// Audio file in: AAC is copied as is; other formats are decoded and
// encoded to AAC.
static int32_t prepare_file_audio(NSString* path, audio_source* audio,
                                  const char** why) {
  if (![[NSFileManager defaultManager] fileExistsAtPath:path]) {
    *why = "audio file not found";
    return VEP_E_IO;
  }
  AVURLAsset* asset = [AVURLAsset URLAssetWithURL:[NSURL fileURLWithPath:path]
                                          options:nil];
  BOOL timedOut = NO;
  AVAssetTrack* track = audio_tracks(asset, &timedOut).firstObject;
  if (timedOut) {
    *why = "timed out reading the audio file";
    return VEP_E_IO;
  }
  if (track == nil) {
    *why = "no audio track in the file";
    return VEP_E_ARGUMENT;
  }
  CMFormatDescriptionRef format =
      (__bridge CMFormatDescriptionRef)track.formatDescriptions.firstObject;
  const AudioStreamBasicDescription* source =
      format != NULL ? CMAudioFormatDescriptionGetStreamBasicDescription(format)
                     : NULL;
  if (source == NULL) {
    *why = "unknown audio format";
    return VEP_E_UNSUPPORTED;
  }
  BOOL copy = source->mFormatID == kAudioFormatMPEG4AAC;
  NSDictionary* readSettings = nil;
  if (!copy) {
    if (source->mChannelsPerFrame > 2) {
      *why = "audio with more than 2 channels is not supported";
      return VEP_E_UNSUPPORTED;
    }
    readSettings = @{
      AVFormatIDKey : @(kAudioFormatLinearPCM),
      AVLinearPCMBitDepthKey : @16,
      AVLinearPCMIsFloatKey : @NO,
      AVLinearPCMIsBigEndianKey : @NO,
      AVLinearPCMIsNonInterleaved : @NO,
    };
    audio->settings = aac_settings(source->mSampleRate,
                                   (int)source->mChannelsPerFrame, 128000);
  }
  NSError* error = nil;
  AVAssetReader* reader = [AVAssetReader assetReaderWithAsset:asset
                                                        error:&error];
  if (reader == nil) {
    *why = "cannot read the audio file";
    return VEP_E_IO;
  }
  AVAssetReaderTrackOutput* output =
      [AVAssetReaderTrackOutput assetReaderTrackOutputWithTrack:track
                                                 outputSettings:readSettings];
  if (![reader canAddOutput:output]) {
    *why = "cannot decode the audio file";
    return VEP_E_UNSUPPORTED;
  }
  [reader addOutput:output];
  audio->present = YES;
  audio->hint = copy ? format : NULL;
  audio->reader = reader;
  audio->output = output;
  audio->track = track;
  return VEP_OK;
}

// Adds the video input and, if any, the audio input to writer.
static int32_t add_inputs(AVAssetWriter* writer, NSDictionary* settings,
                          const audio_source* audio,
                          AVAssetWriterInput** video_out,
                          AVAssetWriterInput** audio_out, const char** why) {
  if (![writer canApplyOutputSettings:settings
                         forMediaType:AVMediaTypeVideo]) {
    *why = "the encoder refused these settings (codec, size, profile)";
    return VEP_E_UNSUPPORTED;
  }
  AVAssetWriterInput* input =
      [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeVideo
                                         outputSettings:settings];
  // Frames are made offline, not captured live: wait for the encoder
  // instead of letting it drop or fail on late frames.
  input.expectsMediaDataInRealTime = NO;
  if (![writer canAddInput:input]) {
    *why = "cannot add the video track";
    return VEP_E_UNSUPPORTED;
  }
  [writer addInput:input];
  *video_out = input;
  *audio_out = nil;
  if (!audio->present) return VEP_OK;
  if (audio->settings != nil &&
      ![writer canApplyOutputSettings:audio->settings
                         forMediaType:AVMediaTypeAudio]) {
    *why = "the AAC encoder refused these audio settings";
    return VEP_E_UNSUPPORTED;
  }
  AVAssetWriterInput* audioInput =
      [AVAssetWriterInput assetWriterInputWithMediaType:AVMediaTypeAudio
                                         outputSettings:audio->settings
                                       sourceFormatHint:audio->hint];
  audioInput.expectsMediaDataInRealTime = NO;
  if (![writer canAddInput:audioInput]) {
    *why = "cannot add the audio track";
    return VEP_E_UNSUPPORTED;
  }
  [writer addInput:audioInput];
  *audio_out = audioInput;
  return VEP_OK;
}

// The format of the PCM samples Dart sends.
static CMAudioFormatDescriptionRef pcm_format(const vep_config* c) {
  AudioStreamBasicDescription pcm = {
      .mSampleRate = c->audio_sample_rate,
      .mFormatID = kAudioFormatLinearPCM,
      .mFormatFlags =
          kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
      .mBytesPerPacket = (UInt32)(2 * c->audio_channels),
      .mFramesPerPacket = 1,
      .mBytesPerFrame = (UInt32)(2 * c->audio_channels),
      .mChannelsPerFrame = (UInt32)c->audio_channels,
      .mBitsPerChannel = 16,
  };
  CMAudioFormatDescriptionRef format = NULL;
  if (CMAudioFormatDescriptionCreate(kCFAllocatorDefault, &pcm, 0, NULL, 0,
                                     NULL, NULL, &format) != noErr) {
    return NULL;
  }
  return format;
}

vep_encoder* vep_encoder_open(const char* path, const vep_config* config,
                              const char* audio_path, int64_t user,
                              vep_callback callback, int32_t* out_code,
                              char* out_error, int32_t error_capacity) {
  @autoreleasepool {
    int32_t code = vep_check_config(config);
    const char* why = "invalid settings";
    if (code == VEP_OK && (path == NULL || callback == NULL)) {
      code = VEP_E_ARGUMENT;
      why = "no path or no callback";
    }
    if (code == VEP_OK && audio_path != NULL && config->audio_sample_rate > 0) {
      code = VEP_E_ARGUMENT;
      why = "an audio file and PCM audio cannot be combined";
    }
    NSDictionary* settings = nil;
    if (code == VEP_OK) {
      code = output_settings(config, &settings);
      if (code != VEP_OK) {
        why = config->alpha ? "alpha needs HEVC in a MOV file"
                            : "HEVC has no baseline profile";
      }
    }
    if (code != VEP_OK) {
      return refuse(out_code, out_error, error_capacity, code, why);
    }

    audio_source audio = {0};
    if (audio_path != NULL) {
      code = prepare_file_audio([NSString stringWithUTF8String:audio_path],
                                &audio, &why);
    } else if (config->audio_sample_rate > 0) {
      audio.present = YES;
      audio.settings = aac_settings(config->audio_sample_rate,
                                    config->audio_channels,
                                    config->audio_bitrate);
    }
    if (code != VEP_OK) {
      return refuse(out_code, out_error, error_capacity, code, why);
    }

    AVFileType type = config->container == VEP_CONTAINER_MOV
                          ? AVFileTypeQuickTimeMovie
                          : AVFileTypeMPEG4;
    NSString* extension = config->container == VEP_CONTAINER_MOV ? @"mov" : @"mp4";
    NSError* error = nil;
    {
      // Check the settings against a writer on a path that does not exist:
      // it writes nothing until it starts, so a refused setting leaves any
      // file at path alone.
      NSString* name = [[NSUUID UUID].UUIDString stringByAppendingPathExtension:extension];
      NSURL* scratch = [NSURL fileURLWithPath:[NSTemporaryDirectory()
                                                  stringByAppendingPathComponent:name]];
      AVAssetWriter* probe = [[AVAssetWriter alloc] initWithURL:scratch
                                                      fileType:type
                                                         error:&error];
      AVAssetWriterInput* unusedVideo = nil;
      AVAssetWriterInput* unusedAudio = nil;
      code = probe == nil ? VEP_E_ENCODER
                          : add_inputs(probe, settings, &audio, &unusedVideo,
                                       &unusedAudio, &why);
      if (probe == nil) why = "cannot create a writer";
    }
    if (code == VEP_OK && audio.reader != nil && ![audio.reader startReading]) {
      code = VEP_E_IO;
      why = "cannot read the audio file";
    }
    if (code != VEP_OK) {
      [audio.reader cancelReading];
      return refuse(out_code, out_error, error_capacity, code, why);
    }

    VEPEncoder* impl = [[VEPEncoder alloc] init];
    impl->_config = *config;
    impl->_user = user;
    impl->_callback = callback;
    impl.path = [NSString stringWithUTF8String:path];
    impl.queue = dispatch_queue_create("video_encoder_plus.encoder",
                                       DISPATCH_QUEUE_SERIAL);
    if (config->audio_sample_rate > 0) {
      impl->_pcmFormat = pcm_format(config);
      if (impl->_pcmFormat == NULL) {
        return refuse(out_code, out_error, error_capacity, VEP_E_ENCODER,
                      "cannot describe the PCM format");
      }
      impl->_pcm = [NSMutableData data];
    }

    // Accepted: now the file at path is replaced.
    NSURL* url = [NSURL fileURLWithPath:impl.path];
    [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
    AVAssetWriter* writer = [[AVAssetWriter alloc] initWithURL:url
                                                      fileType:type
                                                         error:&error];
    AVAssetWriterInput* input = nil;
    AVAssetWriterInput* audioInput = nil;
    if (writer == nil) {
      code = VEP_E_IO;
      why = "cannot create the file";
    } else {
      code = add_inputs(writer, settings, &audio, &input, &audioInput, &why);
    }
    if (code != VEP_OK) {
      [audio.reader cancelReading];
      return refuse(out_code, out_error, error_capacity, code, why);
    }
    AVAssetWriterInputPixelBufferAdaptor* adaptor =
        [AVAssetWriterInputPixelBufferAdaptor
            assetWriterInputPixelBufferAdaptorWithAssetWriterInput:input
                                       sourcePixelBufferAttributes:nil];
    impl->_pool = create_pool(config);
    if (impl->_pool == NULL || ![writer startWriting]) {
      NSString* reason = writer.error.localizedDescription;
      [writer cancelWriting];
      [audio.reader cancelReading];
      [[NSFileManager defaultManager] removeItemAtURL:url error:nil];
      return refuse(out_code, out_error, error_capacity,
                    impl->_pool == NULL ? VEP_E_ENCODER : VEP_E_IO,
                    impl->_pool == NULL ? "cannot allocate frame buffers"
                                        : (reason.UTF8String ?: "cannot write the file"));
    }
    [writer startSessionAtSourceTime:kCMTimeZero];
    impl.writer = writer;
    impl.input = input;
    impl.adaptor = adaptor;
    impl.audioInput = audioInput;
    impl.audioReader = audio.reader;
    impl.audioOutput = audio.output;

    vep_encoder* encoder = calloc(1, sizeof(vep_encoder));
    encoder->impl = (__bridge_retained void*)impl;
    if (out_code != NULL) *out_code = VEP_OK;
    vep_set_message(out_error, error_capacity, "");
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
      if (atomic_load(&impl->_state) != VEPStateDone) {
        [impl notify:VEP_EVENT_SLOT_FREE code:VEP_OK value:slots - left];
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
  if (encoder == NULL || (pcm == NULL && frames > 0) || frames < 0) {
    return VEP_E_ARGUMENT;
  }
  VEPEncoder* impl = impl_of(encoder);
  if (impl->_config.audio_sample_rate <= 0) return VEP_E_STATE;
  if (atomic_load(&impl->_state) != VEPStateOpen) return VEP_E_STATE;
  NSData* data = [NSData
      dataWithBytes:pcm
             length:(NSUInteger)frames * (NSUInteger)impl->_config.audio_channels *
                    2];
  dispatch_async(impl.queue, ^{
    @autoreleasepool {
      if (atomic_load(&impl->_state) == VEPStateDone) return;
      [impl->_pcm appendData:data];
      // Up to a second past the video written so far.
      int64_t ahead = impl->_hasWrittenFrame ? impl->_lastWrittenPts : 0;
      [impl pumpAudioUntil:CMTimeMake(ahead + impl->_config.timescale,
                                      impl->_config.timescale)
                      wait:NO];
    }
  });
  return VEP_OK;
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

// Moves an open or finishing encoder to Cancelling, atomically: a plain
// load-then-store could turn Done back into Cancelling and delete a file
// that was just finished. True if this call made the move.
static bool begin_cancel(VEPEncoder* impl) {
  int state = atomic_load(&impl->_state);
  while (state == VEPStateOpen || state == VEPStateFinishing) {
    if (atomic_compare_exchange_weak(&impl->_state, &state,
                                     VEPStateCancelling)) {
      return true;
    }
  }
  return false;
}

static void cancel_impl(VEPEncoder* impl) {
  if (!begin_cancel(impl)) return;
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
  // From here on nobody listens (e.g. the Dart isolate is gone): never
  // call back again. If the encoder is still open or finishing, drop the
  // file. Queued blocks keep impl alive.
  [impl abandon];
  cancel_impl(impl);
}

const char* vep_encoder_error(vep_encoder* encoder) {
  if (encoder == NULL || encoder->impl == NULL) return "";
  return impl_of(encoder)->_error;
}

// ---- Images -------------------------------------------------------------------

uint8_t* vep_image_load(const char* path, int32_t width, int32_t height,
                        int32_t* out_width, int32_t* out_height,
                        int32_t* out_code) {
  @autoreleasepool {
    int32_t code = VEP_OK;
    uint8_t* pixels = NULL;
    size_t target_width = 0, target_height = 0;
    CGImageSourceRef source = NULL;
    CGImageRef image = NULL;
    if (path == NULL || width < 0 || height < 0 ||
        width > VEP_MAX_DIMENSION || height > VEP_MAX_DIMENSION) {
      code = VEP_E_ARGUMENT;
      goto done;
    }
    if (access(path, R_OK) != 0) {
      code = VEP_E_IO;
      goto done;
    }
    source = CGImageSourceCreateWithURL(
        (__bridge CFURLRef)[NSURL fileURLWithPath:@(path)], NULL);
    if (source == NULL || CGImageSourceGetCount(source) < 1) {
      code = VEP_E_ARGUMENT;
      goto done;
    }
    {
      NSDictionary* properties = CFBridgingRelease(
          CGImageSourceCopyPropertiesAtIndex(source, 0, NULL));
      NSNumber* pixel_width = properties[(id)kCGImagePropertyPixelWidth];
      NSNumber* pixel_height = properties[(id)kCGImagePropertyPixelHeight];
      // A "thumbnail" as large as the image is the image with its EXIF
      // orientation applied. Capped, so a huge picture is decoded scaled
      // down instead of allocating gigabytes.
      NSInteger longest = MAX(pixel_width.integerValue, pixel_height.integerValue);
      NSDictionary* options = @{
        (id)kCGImageSourceCreateThumbnailFromImageAlways : @YES,
        (id)kCGImageSourceCreateThumbnailWithTransform : @YES,
        (id)kCGImageSourceThumbnailMaxPixelSize :
            @(MIN(MAX(longest, 1), (NSInteger)VEP_MAX_DIMENSION)),
      };
      image = CGImageSourceCreateThumbnailAtIndex(
          source, 0, (__bridge CFDictionaryRef)options);
    }
    if (image == NULL) {
      code = VEP_E_ARGUMENT;
      goto done;
    }
    {
      double image_width = (double)CGImageGetWidth(image);
      double image_height = (double)CGImageGetHeight(image);
      target_width = width > 0 ? (size_t)width : (size_t)image_width;
      target_height = height > 0 ? (size_t)height : (size_t)image_height;
      pixels = vep_buffer_alloc((int64_t)(target_width * target_height * 4));
      if (pixels == NULL) {
        code = VEP_E_ENCODER;
        goto done;
      }
      memset(pixels, 0, target_width * target_height * 4);
      CGColorSpaceRef space = CGColorSpaceCreateWithName(kCGColorSpaceSRGB);
      CGContextRef context = CGBitmapContextCreate(
          pixels, target_width, target_height, 8, target_width * 4, space,
          kCGImageAlphaPremultipliedLast | kCGBitmapByteOrder32Big);
      CGColorSpaceRelease(space);
      if (context == NULL) {
        vep_buffer_free(pixels);
        pixels = NULL;
        code = VEP_E_ENCODER;
        goto done;
      }
      // Cover: scale to fill both sides, centre, crop the rest. Row 0 of
      // the buffer is the top of the picture.
      double scale = MAX(target_width / image_width,
                         target_height / image_height);
      double drawn_width = image_width * scale;
      double drawn_height = image_height * scale;
      CGContextSetInterpolationQuality(context, kCGInterpolationHigh);
      CGContextDrawImage(context,
                         CGRectMake((target_width - drawn_width) / 2,
                                    (target_height - drawn_height) / 2,
                                    drawn_width, drawn_height),
                         image);
      CGContextRelease(context);
    }
  done:
    if (image != NULL) CGImageRelease(image);
    if (source != NULL) CFRelease(source);
    if (out_width != NULL) *out_width = pixels != NULL ? (int32_t)target_width : 0;
    if (out_height != NULL) *out_height = pixels != NULL ? (int32_t)target_height : 0;
    if (out_code != NULL) *out_code = code;
    return pixels;
  }
}
