# flutter_video_encoder_plus

Encode frame sequences, and Flutter widgets, to video with the
platform's own hardware encoders (a system ffmpeg on Windows and Linux).

> Work in progress. Nothing is published yet.

## Packages

| Package | What it is |
|---|---|
| [`video_encoder_plus`](packages/video_encoder_plus) | Pure Dart. The encoder: settings, timeline, frame pipeline. Native code (AVAssetWriter on iOS/macOS, MediaCodec on Android) is built by a build hook and called through FFI, so there are no Podspec, SwiftPM or Gradle files to maintain. Windows and Linux use a system ffmpeg. Includes a command-line tool. |
| [`flutter_video_encoder_plus`](packages/flutter_video_encoder_plus) | Flutter. Renders widgets off screen, frame by frame, and feeds them to the encoder. |

The design, the alternatives considered and the roadmap are in
[`docs/architecture.md`](docs/architecture.md) (in Italian).

## Requirements

- iOS 15+, macOS (AVFoundation).
- Android 8.0 (API 26)+: set `minSdk = 26` in your app. Below that,
  opening an encoder fails with `unsupported`.
- Windows, Linux: `ffmpeg` with `libx264`/`libx265` on the `PATH` (or
  `VIDEO_ENCODER_PLUS_FFMPEG`). 5.1 is the oldest accepted; tested with
  9.0.2.

## Development

The repository is a Dart pub workspace driven by
[melos](https://melos.invertase.dev), with the Flutter version pinned by
[FVM](https://fvm.app) in `.fvmrc`.

```sh
fvm install
fvm flutter pub get
fvm dart run melos analyze
fvm dart run melos test
```

## Credits

Inspired by
[flutter_quick_video_encoder](https://github.com/chipweinberger/flutter_quick_video_encoder)
by Chip Weinberger (Unlicense, archived), which this project aims to
replace. No code is carried over.

## License

[MIT](LICENSE)
