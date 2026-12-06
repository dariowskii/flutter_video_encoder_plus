# flutter_video_encoder_plus

Turn Flutter widgets into video files. Widgets are rendered off screen,
frame by frame, faster than real time, and encoded with the platform's
own hardware encoder through
[`video_encoder_plus`](https://github.com/dariowskii/flutter_video_encoder_plus/tree/main/packages/video_encoder_plus).
Nothing is shown on screen and no screen recording is involved.

> Pre-release. Not on pub.dev yet; the API may still change before 1.0.

Typical uses: share cards, animated stories, recaps and stickers made
from the widgets your app already has.

## Platforms

iOS 15+, macOS and Android 8.0+ (API 26: set `minSdk = 26`). See
[`video_encoder_plus`](https://github.com/dariowskii/flutter_video_encoder_plus/tree/main/packages/video_encoder_plus#platforms)
for codecs, audio and known limits. This package re-exports it.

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

`size × pixelRatio` must come out even in both directions.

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
| macOS 27.2, Apple silicon | `flutter test`, 5 tests; files checked with ffprobe | A widget animated over time becomes a video of the right length and colours. `isStatic` skips frames (3 frames built and encoded instead of 90). Cancelling deletes the file. Odd sizes are refused. |
| Android 17 emulator, arm64 | smoke app | `WidgetVideo.render` at 360×640 × 3 (1080×1920), 3 s, 90 frames: length and colours checked with ffprobe/ffmpeg. |
| iOS 27.2 simulator (iPhone 18 Pro) | smoke app | `WidgetVideo.render` at 360×640 × 3 (1080×1920), 3 s, 90 frames: length and colours checked with ffprobe/ffmpeg. |
| Android device, iPhone | — | `WidgetVideo` not run yet. |

For the encoder underneath, see
[what `video_encoder_plus` has been tested on](https://github.com/dariowskii/flutter_video_encoder_plus/tree/main/packages/video_encoder_plus#tested).

## How it works

`OffscreenRenderer` keeps its own `PipelineOwner` and `RenderView`, not
attached to vsync: each frame is built, laid out, painted and read back
with `toImage` at once. While Dart renders the next frame, the native
encoder works on the previous one.

## License

[MIT](https://github.com/dariowskii/flutter_video_encoder_plus/blob/main/LICENSE)
