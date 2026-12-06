<p align="center">
  <img src="https://raw.githubusercontent.com/dariowskii/flutter_video_encoder_plus/main/docs/assets/banner-flutter.png" alt="flutter_video_encoder_plus. Your widgets, as video." width="100%">
</p>

<p align="center">
  <a href="https://pub.dev/packages/flutter_video_encoder_plus"><img src="https://img.shields.io/pub/v/flutter_video_encoder_plus?include_prereleases&logo=dart&label=pub&style=flat-square" alt="pub"></a>
  <a href="https://github.com/dariowskii/flutter_video_encoder_plus/blob/main/LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT license"></a>
  <img src="https://img.shields.io/badge/Flutter-%E2%89%A53.47-02569B?logo=flutter&style=flat-square" alt="Flutter 3.47 or later">
  <img src="https://img.shields.io/badge/Dart-%E2%89%A53.13-0175C2?logo=dart&style=flat-square" alt="Dart 3.13 or later">
  <img src="https://img.shields.io/badge/no%20plugin%20channels-FFI-ff8a3d?style=flat-square" alt="No plugin channels, FFI">
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-15%2B-000?logo=apple&style=flat-square" alt="iOS 15+">
  <img src="https://img.shields.io/badge/macOS-10.15%2B-000?logo=apple&style=flat-square" alt="macOS 10.15+">
  <img src="https://img.shields.io/badge/Android-8.0%2B%20(API%2026)-3DDC84?logo=android&logoColor=white&style=flat-square" alt="Android 8.0+">
</p>

Turn Flutter widgets into video files. Widgets are rendered off screen,
frame by frame, faster than real time, and encoded with the platform's
own hardware encoder through
[`video_encoder_plus`](https://github.com/dariowskii/flutter_video_encoder_plus/tree/main/packages/video_encoder_plus).
Nothing is shown on screen and no screen recording is involved.

> Version 0.x: the API may still change before 1.0.

Typical uses: share cards, animated stories, recaps and stickers made
from the widgets your app already has.

## Platform support

|  | iOS | macOS | Android | Windows, Linux |
|---|:---:|:---:|:---:|:---:|
| **Minimum** | 15.0 | 10.15 | 8.0 (API 26) ¹ | ffmpeg 5.1 |
| **`WidgetVideo`** | ✅ | ✅ | ✅ | not run yet ² |
| **H.264, HEVC** | ✅ | ✅ | ✅ | ✅ |
| **Transparent video** (HEVC alpha, MOV) | ✅ | ✅ | ❌ | ❌ |
| **Audio** | ✅ | ✅ | ✅ | ✅ |
| **Tested** | device + simulator | `flutter test` | emulator | — |

¹ Set `minSdk = 26` in your app.

² Windows and Linux would use the encoder's ffmpeg backend, which is
tested on macOS only.

Codecs, audio and known limits are in
[`video_encoder_plus`](https://github.com/dariowskii/flutter_video_encoder_plus/tree/main/packages/video_encoder_plus#platform-support).
This package re-exports it.

## Usage

Describe the video as a function of time, and render it:

```dart
import 'package:flutter/widgets.dart';
import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';

Future<String> exportCard(BuildContext context, String path) {
  return WidgetVideo.render(
    path: path,
    size: const Size(360, 640), // logical pixels
    pixelRatio: 3, // a 1080 × 1920 video
    duration: const Duration(seconds: 3),
    fps: 30,
    // Theme, localizations and text direction of the app.
    wrap: OffscreenRenderer.wrapFrom(context, pixelRatio: 3),
    builder: (t) => Opacity(
      opacity: (t.inMilliseconds / 1000).clamp(0, 1).toDouble(),
      child: const MyCard(),
    ),
  );
}
```

`wrapFrom` reads what it needs from `context` at once, so the export
can outlive the screen that started it.

Rendering starts once the app has drawn its first frame: before that,
Impeller's OpenGL ES backend on Android cannot read pictures back, and
trying crashes the app.

`builder` gets the time of each frame. Animations must be functions of
that time: tickers and `AnimationController`s do not run off screen.
Load images first, for example with `precacheImage`, since nothing waits
for pictures that load asynchronously.

### Options

| Parameter | What it does |
|---|---|
| `config` | An `EncoderConfig` for codec, bitrate, container, alpha or audio. Its size and frame rate are replaced by `size × pixelRatio` and `fps`. |
| `isStatic` | `(t) → bool`. Return true when the frame at `t` looks like the one before: it is neither rendered nor encoded, the previous one is held. Still parts of a video then cost nothing. |
| `onProgress` | Called with 0..1 after each frame. |
| `isCancelled` | Asked before each frame. When it returns true, the file is deleted and `WidgetVideoCancelled` is thrown. |
| `audioFile` | A file whose audio track goes into the video, cut at `duration`. |

`size × pixelRatio` must come out even in both directions. Parts that
nothing paints are transparent, so they come out black unless `config`
keeps the alpha channel (HEVC in MOV, Apple only): paint a background.

### Lower level

`OffscreenRenderer` renders widgets to `ui.Image`s on its own, for
thumbnails or for driving `VideoEncoder` yourself:

```dart
final renderer = OffscreenRenderer(size: const Size(360, 640), pixelRatio: 3);
final image = await renderer.render(const MyCard());
// ...
image.dispose();
renderer.dispose();
```

## Tested

What has actually been run, as of December 2026:

| Platform | How | What was checked |
|---|---|---|
| macOS 27.2, Apple silicon | `flutter test`, 9 tests; files checked with ffprobe | A widget animated over time becomes a video of the right length and colours. `isStatic` skips frames (3 frames built and encoded instead of 90). Cancelling deletes the file. Odd sizes are refused. An audio file is cut at the duration. With alpha, unpainted areas stay transparent. `wrapFrom` keeps working after its widget is unmounted. |
| Android 17 emulator, arm64 | smoke app | `WidgetVideo.render` at 360×640 × 3 (1080×1920), 3 s, 90 frames: length and colours checked with ffprobe/ffmpeg. |
| iOS 27.2 simulator (iPhone 18 Pro) | smoke app | `WidgetVideo.render` at 360×640 × 3 (1080×1920), 3 s, 90 frames: length and colours checked with ffprobe/ffmpeg. |
| iOS 27.2.1, iPhone Air (profile build), before the 0.1.0 review fixes | smoke app; file copied off the device | `WidgetVideo.render` at 360×640 × 3 (1080×1920), 3 s, 90 frames: length and colours checked with ffprobe/ffmpeg. |
| Android device | — | `WidgetVideo` not run yet. |

For the encoder underneath, see
[what `video_encoder_plus` has been tested on](https://github.com/dariowskii/flutter_video_encoder_plus/tree/main/packages/video_encoder_plus#tested).

## How it works

`OffscreenRenderer` keeps its own `PipelineOwner` and `RenderView`, not
attached to vsync: each frame is built, laid out, painted and read back
with `toImage` at once. While Dart renders the next frame, the native
encoder works on the previous one.

## License

[MIT](https://github.com/dariowskii/flutter_video_encoder_plus/blob/main/LICENSE)
