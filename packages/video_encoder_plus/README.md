# video_encoder_plus

Encode RGBA frames to H.264 or HEVC video with the platform's own
hardware encoder, from Dart. No FFmpeg, no method channels, no plugin
registration: the native code is compiled by a
[build hook](https://dart.dev/tools/hooks) and called through FFI, so the
package works in Flutter apps and in plain Dart programs alike.

> Pre-release. Not on pub.dev yet; the API may still change before 1.0.

For Flutter widgets rendered straight to video, see
[`flutter_video_encoder_plus`](https://github.com/dariowskii/flutter_video_encoder_plus/tree/main/packages/flutter_video_encoder_plus).

## Features

- **Frames with their own times.** Each frame says when it starts and
  lasts until the next one, so a still picture held for 3 s is one
  frame, not 90. `finish(end: …)` holds the last frame until the end.
- **Bounded memory.** `addFrame` copies the frame into one of a few
  native slots and returns; it waits only when every slot is busy.
- **H.264 and HEVC**, profile, bitrate, keyframe interval, BT.709 or
  BT.601 colour tags, MP4 or MOV.
- **HEVC with alpha** (Apple platforms, MOV).
- **Audio:** an AAC track from 16-bit PCM you push, or the audio track
  of a file. The video's length wins: audio past the end is cut.
- **Any size on Android:** sizes the encoder refuses are padded up to a
  multiple of 16, never scaled; `outputSize` reports the real size.

## Platforms

| Platform | Backend | Notes |
|---|---|---|
| iOS 15+ | AVAssetWriter (VideoToolbox) | |
| macOS | AVAssetWriter (VideoToolbox) | Also from `dart test` and `dart run`. |
| Android 8.0+ (API 26) | NDK MediaCodec + MediaMuxer, frames drawn through EGL | MP4 only, no alpha. Set `minSdk = 26`. |
| Windows, Linux | — | Planned: a system `ffmpeg` process. Today `open` throws `unsupported`. |

## Usage

```dart
import 'dart:typed_data';

import 'package:video_encoder_plus/video_encoder_plus.dart';

Future<void> main() async {
  const width = 1080;
  const height = 1920;
  final encoder = await VideoEncoder.open(
    path: 'out.mp4',
    config: const EncoderConfig(width: width, height: height),
  );
  // width × height × 4 bytes of RGBA, row 0 at the top.
  Uint8List solid(int r, int g, int b) {
    final rgba = Uint8List(width * height * 4);
    for (var i = 0; i < rgba.length; i += 4) {
      rgba
        ..[i] = r
        ..[i + 1] = g
        ..[i + 2] = b
        ..[i + 3] = 255;
    }
    return rgba;
  }

  await encoder.addFrame(solid(255, 0, 0), at: Duration.zero);
  await encoder.addFrame(solid(0, 0, 255), at: const Duration(seconds: 2));
  // Red for 2 s, then blue held until 5 s.
  await encoder.finish(end: const Duration(seconds: 5));
}
```

If anything goes wrong before `finish`, call `cancel()`: it deletes the
partial file.

### Settings

```dart
const config = EncoderConfig(
  width: 1080, // even
  height: 1350, // even
  codec: .hevc,
  profile: .main,
  bitrate: 8000000,
  keyframeInterval: Duration(seconds: 1),
  color: .bt709,
  container: .mp4,
  frameRate: 30, // a rate-control hint; frames may come at any times
);
```

`config.problems` lists what is wrong with a configuration; `open` throws
`VideoEncoderException` with `argument` for the first one.

### Audio

From PCM, interleaved signed 16-bit samples:

```dart
final encoder = await VideoEncoder.open(
  path: 'out.mp4',
  config: const EncoderConfig(
    width: 1080,
    height: 1920,
    audio: AudioConfig(sampleRate: 44100, channels: 2, bitrate: 128000),
  ),
);
await encoder.addAudio(samples); // Int16List
```

Samples follow each other without gaps, the first at time zero, and can
be pushed before, between or after frames. Audio past the end of the
video is dropped; shorter audio leaves the rest of the video silent. A
track that never gets samples is silence as long as the video.

From a file:

```dart
final encoder = await VideoEncoder.open(
  path: 'out.mp4',
  config: const EncoderConfig(width: 1080, height: 1920),
  audioFile: 'music.m4a',
);
```

An AAC track is copied as is; other formats (WAV, MP3, …) are decoded and
encoded to AAC. `audioFile` and `EncoderConfig.audio` cannot be combined.

### Alpha

```dart
const config = EncoderConfig(
  width: 1080,
  height: 1920,
  codec: .hevc,
  container: .mov,
  alpha: true,
);
```

Frames are then **premultiplied** RGBA, which is what Flutter's
`Image.toByteData()` gives. Apple platforms only.

### Errors

Calls throw `VideoEncoderException`, whose `error` is one of:

| `VideoEncoderError` | Meaning |
|---|---|
| `argument` | A setting or argument is not valid: odd size, times going back, an audio file without audio. |
| `unsupported` | This platform's encoder cannot do it: alpha or MOV on Android, Android below API 26, a desktop without a backend. |
| `state` | The encoder was already finished, cancelled or failed. |
| `io` | A file cannot be created, written or read. |
| `encoder` | The platform encoder failed. |

## Known limits

- **Android emulator:** its software H.264 encoder silently gives
  Constrained Baseline when High is asked. Hardware encoders are not
  checked yet.
- **Android audio from PCM** starts about 46 ms late: Android's MP4
  writer has no edit list for the AAC encoder's priming. Apple
  compensates for it.
- Android has been run on the emulator only so far.

## How it works

`hook/build.dart` compiles `native/` with
[`native_toolchain_c`](https://pub.dev/packages/native_toolchain_c) for
the target (Objective-C and AVFoundation on Apple, C and the NDK on
Android) and bundles it as a code asset. Dart calls the C API in
[`native/include/vep.h`](https://github.com/dariowskii/flutter_video_encoder_plus/blob/main/packages/video_encoder_plus/native/include/vep.h)
through `@Native` bindings, and the encoder reports back on a
`NativeCallable.listener`. Each encoder has its own native queue or
thread, so encoding runs while Dart prepares the next frame.

## License

[MIT](https://github.com/dariowskii/flutter_video_encoder_plus/blob/main/LICENSE)
