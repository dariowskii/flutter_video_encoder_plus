<p align="center">
  <img src="https://raw.githubusercontent.com/dariowskii/flutter_video_encoder_plus/main/docs/assets/banner-encoder.png" alt="video_encoder_plus. Frames in. Video out." width="100%">
</p>

<p align="center">
  <a href="https://pub.dev/packages/video_encoder_plus"><img src="https://img.shields.io/pub/v/video_encoder_plus?include_prereleases&logo=dart&label=pub&style=flat-square" alt="pub"></a>
  <a href="https://github.com/dariowskii/flutter_video_encoder_plus/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/Dart-%E2%89%A53.13-0175C2?logo=dart&style=flat-square" alt="Dart 3.13 or later">
  <img src="https://img.shields.io/badge/FFI-build%20hooks-ff8a3d?style=flat-square" alt="FFI and build hooks">
  <img src="https://img.shields.io/badge/codecs-H.264%20%7C%20HEVC%20%7C%20AAC-555?style=flat-square" alt="H.264, HEVC, AAC">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-15%2B-000?logo=apple&style=flat-square" alt="iOS 15+">
  <img src="https://img.shields.io/badge/macOS-10.15%2B-000?logo=apple&style=flat-square" alt="macOS 10.15+">
  <img src="https://img.shields.io/badge/Android-8.0%2B%20(API%2026)-3DDC84?logo=android&logoColor=white&style=flat-square" alt="Android 8.0+">
  <img src="https://img.shields.io/badge/Windows-ffmpeg-0078D6?style=flat-square" alt="Windows through ffmpeg">
  <img src="https://img.shields.io/badge/Linux-ffmpeg-FCC624?logo=linux&logoColor=black&style=flat-square" alt="Linux through ffmpeg">
</p>

Encode RGBA frames to H.264 or HEVC video with the platform's own
hardware encoder, from Dart. No method channels, no plugin registration:
the native code is compiled by a
[build hook](https://dart.dev/tools/hooks) and called through FFI, so the
package works in Flutter apps and in plain Dart programs alike. Windows
and Linux use a system `ffmpeg` instead. A command-line tool turns
pictures or raw frames into a video.

> Version 0.x: the API may still change before 1.0.

For Flutter widgets rendered straight to video, see
[`flutter_video_encoder_plus`](https://github.com/dariowskii/flutter_video_encoder_plus/tree/main/packages/flutter_video_encoder_plus).

## Features

- **Frames with their own times.** Each frame says when it starts and
  lasts until the next one, so a still picture held for 3 s is one
  frame, not 90. `finish(end: …)` holds the last frame until the end.
- **Bounded memory for frames.** `addFrame` copies the frame into one
  of a few native slots and returns; it waits only when every slot is
  busy.
- **H.264 and HEVC**, profile, bitrate, keyframe interval, BT.709 or
  BT.601 colour tags, MP4 or MOV.
- **HEVC with alpha** (Apple platforms, MOV).
- **Audio:** an AAC track from 16-bit PCM you push, or the audio track
  of a file. The video's length wins: audio past the end is cut.
- **Any size on Android:** sizes the encoder refuses are padded up to a
  multiple of 16, never scaled; `outputSize` reports the real size.
- **A command-line tool** for slideshows, frame sequences and raw RGBA
  from another program.

## Platform support

|  | iOS | macOS | Android | Windows | Linux |
|---|:---:|:---:|:---:|:---:|:---:|
| **Minimum** | 15.0 | 10.15 | 8.0 (API 26) | ffmpeg 5.1 | ffmpeg 5.1 |
| **Backend** | AVAssetWriter | AVAssetWriter | MediaCodec + MediaMuxer ³ | system `ffmpeg` with `libx264`/`libx265` | system `ffmpeg` with `libx264`/`libx265` |
| **H.264** | ✅ | ✅ | ✅ | ✅ | ✅ |
| **HEVC** | ✅ | ✅ | ✅ ¹ | ✅ | ✅ |
| **HEVC with alpha** | ✅ | ✅ | ❌ | ❌ | ❌ |
| **MP4** | ✅ | ✅ | ✅ | ✅ | ✅ |
| **MOV** | ✅ | ✅ | ❌ | ✅ | ✅ |
| **AAC from PCM** | ✅ | ✅ | ✅ | ✅ | ✅ |
| **Audio from a file** | ✅ | ✅ | ✅ | ✅ ² | ✅ ² |
| **Tested** | device + simulator | full test suite | emulator only | backend on macOS ⁴ | backend on macOS ⁴ |

¹ When the device has an HEVC encoder.

² Always re-encoded to AAC.

³ Sizes the encoder refuses are padded up to a multiple of 16, never
scaled; `outputSize` reports the real size. Set `minSdk = 26`.

⁴ The ffmpeg backend is tested on macOS with ffmpeg 9.0.2; Windows and
Linux themselves are not run yet. See [Tested](#tested).

`EncoderBackend.ffmpeg` forces the ffmpeg backend anywhere. It runs the
`ffmpeg` on the `PATH`, or the one named by the
`VIDEO_ENCODER_PLUS_FFMPEG` environment variable; without a usable one,
`open` throws `unsupported`. Audio files are always re-encoded to AAC
there.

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

Always end an encoder with `finish` or `cancel`. If anything goes wrong
before `finish`, call `cancel()`: it deletes the partial file. An
encoder left open holds native memory and keeps the isolate alive.

The video starts with its first frame, which is shown from zero
whatever its time. Frame times must increase by at least 1/90000 s.
`open` replaces a file already at `path` only once the settings and the
audio source are accepted.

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
`VideoEncoderException` with `argument` for the first one. Sizes go up
to `EncoderConfig.maxDimension` (16384) and bitrates up to
`EncoderConfig.maxBitrate`; audio sample rates must be one of
`AudioConfig.sampleRates`.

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

Samples follow each other without gaps, the first at time zero. Audio
past the end of the video is dropped; shorter audio leaves the rest of
the video silent. A track that never gets samples is silence as long as
the video.

Give audio in step with the frames: what `addAudio` has received may
end at most `VideoEncoder.maxAudioLead` (10 s) after the last frame's
time, so memory stays bounded. Samples that would go further are
refused with `argument`; add frames first. To keep a picture on screen
under longer audio, add the same frame again: held frames cost little.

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

Calls throw `VideoEncoderException`. Its `message` says what went
wrong, with the platform's reason when there is one, and its `code` is
one of:

| `VideoEncoderErrorCode` | Meaning |
|---|---|
| `argument` | A setting or argument is not valid: odd size, times going back, an audio file without audio. |
| `unsupported` | This platform's encoder cannot do it: alpha or MOV on Android, Android below API 26, a desktop without a backend. |
| `state` | The encoder was already finished, cancelled or failed. |
| `io` | A file cannot be created, written or read (for example, its folder does not exist). |
| `encoder` | The platform encoder failed. |

## Command line

```sh
# A slideshow: each picture for its own time.
dart run video_encoder_plus --manifest slides.json -o out.mp4

# A frame sequence, scaled to cover 1080x1920, with music.
dart run video_encoder_plus --images "frames/*.png" --fps 30 \
    --size 1080x1920 --audio music.m4a -o out.mp4

# Raw RGBA frames from another program.
producer | dart run video_encoder_plus --raw --size 1080x1920 --fps 30 \
    -o out.mp4
```

`slides.json` is a list of pictures and how long each one stays on
screen, in seconds; paths are relative to the file:

```json
[
  {"file": "title.png", "duration": 2.5},
  {"file": "photo.jpg", "duration": 4}
]
```

Pictures are decoded with ImageIO on macOS and with ffmpeg elsewhere,
turned by their EXIF orientation, and scaled to cover the video size
(centred, the overflow cropped). Without `--size` the first picture sets
it. `--codec`, `--profile`, `--bitrate`, `--keyframe-interval`,
`--color`, `--duration` and `--backend` are there too: see `--help`.
`--images` takes files in name order, so zero-pad the numbers
(`frame002.png`).
Ctrl-C stops the tool and deletes the partial file.

Add `video_encoder_plus` to a project's dependencies and use `dart run`,
or build a standalone executable with `dart build cli`. The build hook
compiles the native library in both cases.

## Tested

What has actually been run, as of December 2026:

| Platform | How | What was checked |
|---|---|---|
| macOS 27.2, Apple silicon (Xcode 27.2) | `dart test`, 108 tests; files checked with ffprobe/ffmpeg 9.0.2 | Every encoder and audio case on both the native and the ffmpeg backend. Frame counts and timestamps, held frames, exact durations, colours after the round trip, colour tags, profile, HEVC in MOV. HEVC alpha read back with AVFoundation (native). AAC from PCM and from `.m4a`/`.wav` files: length, volume, clean decode. Cut and silent tracks. Cancel and failures leave no file; error codes. Image decoding with ImageIO and with ffmpeg (EXIF rotation, cover crop, transparency). The command line: manifest, pattern, raw stdin, Ctrl-C. A failure forced mid-stream, cancel racing finish, paths with dashes, colons and accents, refused opens that keep the old file. Audio refused past `maxAudioLead`. An encoder left open keeps its process alive; isolates killed while encoding do not crash the process. |
| iOS 27.2.1, iPhone Air (profile build), before the 0.1.0 review fixes | smoke app and benchmark app; files copied off the device and checked with ffprobe/ffmpeg on the Mac | The same smoke cases as the simulator, on the hardware encoder: exact durations and held frames, colours, orientation, High and Main profiles, the 7 audio cases (exactly 2.000 s), clean decodes. The benchmark encodes H.264 at 1080×1920 and 1080×1350. The test suite does not run on the device. |
| iOS 27.2 simulator (iPhone 18 Pro) | smoke app; files checked with ffprobe/ffmpeg on the Mac | The Android smoke cases except padding: durations and held frames, colours, orientation, High and Main profiles, cancel, the 7 audio cases (exactly 2.000 s: the AAC priming is compensated), audio file errors. |
| Android 17 emulator, arm64 (software encoder) | smoke app; files pulled and checked with ffprobe/ffmpeg on the Mac | Durations and held frames, colours, orientation, Main profile, cancel, padding (1080×1350 to 1088×1360). 7 audio cases: PCM, cut, short, silent, late, AAC copy, WAV. Audio file errors. |
| Android device | — | Not run yet: hardware encoders are untested. |
| Windows, Linux | — | Not run yet. The ffmpeg backend they use is tested on macOS. |

## Known limits

- **Android emulator:** its software H.264 encoder silently gives
  Constrained Baseline when High is asked. Hardware encoders are not
  checked yet.
- **Android audio from PCM** starts about 46 ms late: Android's MP4
  writer has no edit list for the AAC encoder's priming. Apple
  compensates for it.
- Android has been run on the emulator only so far.
- The ffmpeg backend and the command line have been tested on macOS
  only.
- **Android colours on real hardware:** frames reach the encoder
  through a GL surface, and some hardware encoders convert with their
  own matrix whatever the BT.709 or BT.601 tag says. Checked on the
  emulator only.
- **Android emulator with Impeller (OpenGL ES):** rendering some
  widgets off screen (the benchmark scene, with blurred shadows)
  crashes Flutter's raster thread, before any encoder is involved. It
  works with `--no-enable-impeller`. Seen with Flutter 3.50.1 on the
  Android 17 emulator; real devices are not checked yet.
- **ffmpeg backend paths:** it reads and writes local files only;
  URLs and other ffmpeg protocols are refused.
- Pictures decoded by ffmpeg (the command line on Windows and Linux)
  ignore colour profiles: a Display P3 photo, such as an iPhone picture,
  comes out duller than with ImageIO, which converts it to sRGB.

## How it works

On Windows and Linux the ffmpeg backend sends frames to ffmpeg's stdin as
a Matroska stream of raw RGBA, each frame with its own time, so held
frames cost nothing there either.

`hook/build.dart` compiles `native/` with
[`native_toolchain_c`](https://pub.dev/packages/native_toolchain_c) for
the target (Objective-C and AVFoundation on Apple, C and the NDK on
Android) and bundles it as a code asset. Dart calls the C API in
[`native/include/vep.h`](https://github.com/dariowskii/flutter_video_encoder_plus/blob/main/packages/video_encoder_plus/native/include/vep.h)
through `@Native` bindings, and the encoder reports back on a
`NativeCallable.listener`. Each encoder has its own native queue or
thread, so encoding runs while Dart prepares the next frame.

`package:video_encoder_plus/benchmark.dart` has `NativeProbe`, which
reports whether the native library loaded and whether a H.264 session
of a given size can be made, and `NativeFrameBuffer`, for timing the
copy of frames into native memory. Encoding does not need either.

## License

[MIT](https://github.com/dariowskii/flutter_video_encoder_plus/blob/main/LICENSE)
