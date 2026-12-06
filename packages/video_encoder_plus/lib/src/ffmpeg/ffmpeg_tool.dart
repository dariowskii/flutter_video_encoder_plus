import 'dart:io';

import 'package:video_encoder_plus/src/encoder.dart';

/// The system `ffmpeg` the ffmpeg backend runs: the one named by the
/// `VIDEO_ENCODER_PLUS_FFMPEG` environment variable, else `ffmpeg` on
/// the `PATH`. Checked once per process.
final class FfmpegTool._(
  /// Executable to run.
  final String executable,

  /// Encoders it offers (`libx264`, `aac`, …).
  final Set<String> encoders,
) {
  /// Wraps a checked executable.
  this;

  /// Oldest release accepted: `-fps_mode` arrived in 5.1.
  static const ({int major, int minor}) minimum = (major: 5, minor: 1);

  static Future<FfmpegTool>? _found;

  /// The checked tool; throws [VideoEncoderException] with
  /// [VideoEncoderErrorCode.unsupported] when there is none usable.
  static Future<FfmpegTool> find() async {
    try {
      return await (_found ??= _find());
    } on VideoEncoderException {
      _found = null; // installed later: look again next time
      rethrow;
    }
  }

  static Future<FfmpegTool> _find() async {
    final executable =
        Platform.environment['VIDEO_ENCODER_PLUS_FFMPEG'] ?? 'ffmpeg';
    final ProcessResult version;
    final ProcessResult list;
    try {
      version = await Process.run(executable, ['-hide_banner', '-version']);
      list = await Process.run(executable, ['-hide_banner', '-encoders']);
    } on ProcessException {
      throw VideoEncoderException(
        .unsupported,
        'ffmpeg not found ($executable): install it, or set '
        'VIDEO_ENCODER_PLUS_FFMPEG to its path',
      );
    }
    final release = RegExp(r'ffmpeg version n?(\d+)\.(\d+)')
        .firstMatch('${version.stdout}');
    // Builds from git ("N-1234-g…") carry no release: let them through.
    if (release != null) {
      final major = int.parse(release.group(1)!);
      final minor = int.parse(release.group(2)!);
      if (major < minimum.major ||
          (major == minimum.major && minor < minimum.minor)) {
        throw VideoEncoderException(
          .unsupported,
          'ffmpeg $major.$minor is too old: ${minimum.major}.'
          '${minimum.minor} or newer is needed',
        );
      }
    }
    final encoders = {
      for (final line in '${list.stdout}'.split('\n'))
        if (RegExp(r'^\s*[VAS][\w.]{5}\s+(\S+)').firstMatch(line)
            case final match?)
          match.group(1)!,
    };
    return FfmpegTool._(executable, encoders);
  }
}
