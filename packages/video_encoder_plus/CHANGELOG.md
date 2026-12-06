## 0.1.0

First release.

* `VideoEncoder`: RGBA frames with their own times to H.264 or HEVC, in
  MP4 or MOV, with the platform's hardware encoder through FFI
  (AVAssetWriter on iOS and macOS, MediaCodec on Android) or a system
  `ffmpeg` on Windows and Linux.
* Held frames cost nothing; `finish(end:)` holds the last one.
* Bounded memory for frames: a few native slots, `addFrame` waits when
  they are all busy.
* AAC audio from 16-bit PCM, given in step with the frames (at most
  `VideoEncoder.maxAudioLead` ahead), or from a file; HEVC with alpha on Apple
  platforms; padding to sizes the Android encoder accepts.
* Errors carry a `VideoEncoderErrorCode` and the platform's reason.
* Limits as constants: `EncoderConfig.maxDimension`,
  `EncoderConfig.maxBitrate`, `AudioConfig.sampleRates`,
  `AudioConfig.maxBitrate`.
* A command-line tool: slideshows from a manifest, frame sequences, raw
  RGBA from stdin.
* `package:video_encoder_plus/benchmark.dart`: `NativeProbe` and
  `NativeFrameBuffer`, for checking and timing the native side.
