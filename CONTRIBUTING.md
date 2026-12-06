# Contributing

Thanks for helping. Bug reports, fixes, tests on platforms not covered
yet, and new features are all welcome.

## Before you start

- **Bugs:** open an issue with the bug template. A short program or
  widget that shows the problem, and `ffprobe` output of the file it
  writes, make a fix much faster.
- **Features:** open an issue first and describe what you need and why.
  Changes to the public API or to the C ABI are easier to agree on before
  the code is written.
- **Security problems:** do not open an issue; see
  [SECURITY.md](SECURITY.md).
- **Small fixes** (typos, docs, an obvious bug) can go straight to a
  pull request.

## Set up

The repository is a Dart pub workspace driven by
[melos](https://melos.invertase.dev). The Flutter version is pinned by
[FVM](https://fvm.app) in `.fvmrc`.

```sh
fvm install
fvm flutter pub get
```

The examples below use `fvm dart` and `fvm flutter`. Plain `dart` and
`flutter` work too, if their version matches `.fvmrc`.

## Layout

| Path | What is there |
|---|---|
| `packages/video_encoder_plus/lib` | The pure Dart API, the FFI bindings, the ffmpeg backend, the command-line tool. No `flutter` import. |
| `packages/video_encoder_plus/native` | The C API (`include/vep.h`), the Apple backend (`src/vep_apple.m`) and the Android backend (`src/vep_android.c`). |
| `packages/video_encoder_plus/hook/build.dart` | Compiles `native/` for the target with `native_toolchain_c`. |
| `packages/flutter_video_encoder_plus` | `OffscreenRenderer` and `WidgetVideo`. |
| `packages/flutter_video_encoder_plus/example` | The demo app, the benchmark and the smoke app (`lib/smoke.dart`). |
| `docs/` | Design notes and the plan, partly in Italian. |

## Checks

Run these before you open a pull request:

```sh
fvm dart run melos analyze
fvm dart run melos format:check
fvm dart run melos test
```

- The tests of `video_encoder_plus` run on **macOS** only
  (`@TestOn('mac-os')`): they drive the native Apple backend and the
  ffmpeg backend there. On other systems they are skipped.
- Tests that use the ffmpeg backend, or check files with `ffprobe`, need
  `ffmpeg` from Homebrew (`/opt/homebrew/bin`). Without it they are
  skipped, not failed.
- CI runs only when a maintainer starts it by hand. Your local results
  are what the review starts from, so say in the pull request what you
  ran and where.

### Native changes

- **Apple** (`vep_apple.m`): `fvm dart test` in
  `packages/video_encoder_plus` on a Mac covers it.
- **Android** (`vep_android.c`): no automated test runs on Android. Run
  the smoke app on an emulator or a device and check the files it
  writes:

  ```sh
  cd packages/flutter_video_encoder_plus/example
  fvm flutter run -t lib/smoke.dart
  ```

  Say which device or emulator you used: emulators use a software
  encoder, so results on real hardware are especially useful.
- **The C API** (`vep.h`): if a function's signature or meaning, or
  the layout of `vep_config`, changes, bump `VEP_ABI_VERSION` there and
  `vepAbiVersion` in `lib/src/native/bindings.dart`, and keep the
  `VepConfig` struct there field for field with the C one.
- **Failure paths:** `vep_config.test_fail_frame` (through
  `NativeVideoEncoder.open(testFailFrame:)`) makes the native encoder
  fail when that frame is written. Use it to test what callers see
  when the platform encoder fails; never set it outside tests.

## Code style

- Modern Dart (SDK 3.13 or later): primary constructors, dot shorthands,
  exhaustive switches and patterns. The lints in `analysis_options.yaml`
  (`very_good_analysis`) enforce most of it.
- `dart format` decides formatting.
- Public API gets doc comments.
- `video_encoder_plus` stays pure Dart: it must not import Flutter.
- Keep the native code in C or Objective-C, built by the build hook: no
  Podspec, Gradle or CMake files.

## Commits and pull requests

- One logical change per commit. The subject says what changes, in the
  imperative ("Pad odd sizes on Android"); the body says why.
- Add a line to the `CHANGELOG.md` of each package you change, under an
  `Unreleased` heading at the top.
- Add or update tests for behaviour changes.
- Open the pull request against `main` and fill in the template.

## License

By contributing, you agree that your contributions are licensed under
the [MIT License](LICENSE) of this repository.
