import 'package:code_assets/code_assets.dart';
import 'package:hooks/hooks.dart';
import 'package:logging/logging.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

/// Builds the native library for the target: Objective-C on Apple
/// platforms, C on Android. The Dart side binds it through `@Native`
/// in `lib/src/native/bindings.dart`.
void main(List<String> args) async {
  await build(args, (input, output) async {
    if (!input.config.buildCodeAssets) return;
    final os = input.config.code.targetOS;
    final apple = os == OS.iOS || os == OS.macOS;
    final android = os == OS.android;
    // Elsewhere (Windows, Linux) encoding goes through a system ffmpeg:
    // nothing to build, so no C toolchain is needed.
    if (!apple && !android) return;
    await CBuilder.library(
      name: 'video_encoder_plus',
      assetName: 'src/native/bindings.dart',
      sources: [
        'native/src/vep_common.c',
        if (apple) 'native/src/vep_apple.m' else 'native/src/vep_android.c',
      ],
      includes: ['native/include'],
      language: apple ? Language.objectiveC : Language.c,
      frameworks: apple
          ? const [
              'Foundation',
              'AVFoundation',
              'CoreFoundation',
              'CoreMedia',
              'CoreGraphics',
              'CoreVideo',
              'ImageIO',
              'VideoToolbox',
              'Accelerate',
            ]
          : const [],
      libraries: android
          ? const ['mediandk', 'android', 'EGL', 'GLESv2', 'log']
          : const [],
      flags: [
        if (apple) ...[
          '-fobjc-arc',
          // Newer APIs must be guarded with @available: the app's
          // deployment target may be older than the SDK.
          '-Werror=unguarded-availability-new',
        ],
        // API 26 symbols stay weak below API 26; every use is guarded by
        // __builtin_available (enforced as an error).
        if (android) ...[
          '-D__ANDROID_UNAVAILABLE_SYMBOLS_ARE_WEAK__',
          '-Werror=unguarded-availability',
        ],
      ],
    ).run(
      input: input,
      output: output,
      logger: Logger('')
        ..level = Level.ALL
        // Hook output is the build log; print is the channel for it.
        // ignore: avoid_print
        ..onRecord.listen((record) => print(record.message)),
    );
  });
}
