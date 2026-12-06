<p align="center">
  <img src="https://raw.githubusercontent.com/dariowskii/flutter_video_encoder_plus/main/docs/assets/banner-root.png" alt="flutter_video_encoder_plus. Pixels to video, the native way." width="100%">
</p>

<p align="center">
  <a href="https://pub.dev/packages/video_encoder_plus"><img src="https://img.shields.io/pub/v/video_encoder_plus?include_prereleases&logo=dart&label=video_encoder_plus&style=flat-square" alt="video_encoder_plus on pub"></a>
  <a href="https://pub.dev/packages/flutter_video_encoder_plus"><img src="https://img.shields.io/pub/v/flutter_video_encoder_plus?include_prereleases&logo=flutter&label=flutter_video_encoder_plus&style=flat-square" alt="flutter_video_encoder_plus on pub"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue?style=flat-square" alt="MIT license"></a>
</p>

<p align="center">
  <img src="https://img.shields.io/badge/iOS-15%2B-000?logo=apple&style=flat-square" alt="iOS 15+">
  <img src="https://img.shields.io/badge/macOS-10.15%2B-000?logo=apple&style=flat-square" alt="macOS 10.15+">
  <img src="https://img.shields.io/badge/Android-8.0%2B%20(API%2026)-3DDC84?logo=android&logoColor=white&style=flat-square" alt="Android 8.0+">
  <img src="https://img.shields.io/badge/Windows-ffmpeg-0078D6?style=flat-square" alt="Windows through ffmpeg">
  <img src="https://img.shields.io/badge/Linux-ffmpeg-FCC624?logo=linux&logoColor=black&style=flat-square" alt="Linux through ffmpeg">
</p>

Encode frame sequences, and Flutter widgets, to H.264 or HEVC video with
the platform's own hardware encoders, through FFI: no plugin channels,
no Podspec or Gradle files. Windows and Linux use a system ffmpeg.

> Work in progress. Nothing is published yet.

## Packages

| Package | What it is |
|---|---|
| [`video_encoder_plus`](packages/video_encoder_plus) | Pure Dart. The encoder: settings, timeline, frame pipeline. Native code (AVAssetWriter on iOS/macOS, MediaCodec on Android) is built by a build hook and called through FFI, so there are no Podspec, SwiftPM or Gradle files to maintain. Windows and Linux use a system ffmpeg. Includes a command-line tool. |
| [`flutter_video_encoder_plus`](packages/flutter_video_encoder_plus) | Flutter. Renders widgets off screen, frame by frame, and feeds them to the encoder. |

The design, the alternatives considered and the roadmap are in
[`docs/architecture.md`](docs/architecture.md) (in Italian).

## Platform support

|  | iOS | macOS | Android | Windows | Linux |
|---|:---:|:---:|:---:|:---:|:---:|
| **Minimum** | 15.0 | 10.15 | 8.0 (API 26) | ffmpeg 5.1 | ffmpeg 5.1 |
| **Backend** | AVAssetWriter | AVAssetWriter | MediaCodec | system `ffmpeg` | system `ffmpeg` |
| **H.264, HEVC** | ✅ | ✅ | ✅ | ✅ | ✅ |
| **HEVC with alpha** | ✅ | ✅ | ❌ | ❌ | ❌ |
| **AAC audio** | ✅ | ✅ | ✅ | ✅ | ✅ |
| **Widgets to video** | ✅ | ✅ | ✅ | not run yet | not run yet |

- Android: set `minSdk = 26` in your app. Below that, opening an encoder
  fails with `unsupported`.
- Windows, Linux: `ffmpeg` with `libx264`/`libx265` on the `PATH` (or
  `VIDEO_ENCODER_PLUS_FFMPEG`). 5.1 is the oldest accepted; tested with
  9.0.2, on macOS only so far.

What has been run where is listed in each package's README, under
"Tested".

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

## Contributing

Fixes, tests on more devices and new features are welcome: see
[CONTRIBUTING.md](CONTRIBUTING.md) and the
[code of conduct](CODE_OF_CONDUCT.md). Security problems go through
[SECURITY.md](SECURITY.md).

## Credits

Inspired by
[flutter_quick_video_encoder](https://github.com/chipweinberger/flutter_quick_video_encoder)
by Chip Weinberger (Unlicense, archived), which this project aims to
replace. No code is carried over.

## License

[MIT](LICENSE)
