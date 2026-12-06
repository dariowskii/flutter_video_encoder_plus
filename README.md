# flutter_video_encoder_plus

Encode frame sequences, and Flutter widgets, to video with the
platform's own hardware encoders. No FFmpeg.

> Work in progress. Nothing is published yet.

## Packages

| Package | What it is |
|---|---|
| [`video_encoder_plus`](packages/video_encoder_plus) | Pure Dart. The encoder: settings, timeline, frame pipeline. Native code (AVAssetWriter on iOS/macOS, MediaCodec on Android) is built by a build hook and called through FFI, so there are no Podspec, SwiftPM or Gradle files to maintain. Also usable from Dart command-line tools. |
| [`flutter_video_encoder_plus`](packages/flutter_video_encoder_plus) | Flutter. Renders widgets off screen, frame by frame, and feeds them to the encoder. |

The design, the alternatives considered and the roadmap are in
[`docs/architecture.md`](docs/architecture.md) (in Italian).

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
