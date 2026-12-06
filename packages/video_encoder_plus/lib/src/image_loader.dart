import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:video_encoder_plus/src/config.dart';
import 'package:video_encoder_plus/src/encoder.dart';
import 'package:video_encoder_plus/src/ffmpeg/ffmpeg_encoder.dart';
import 'package:video_encoder_plus/src/ffmpeg/ffmpeg_tool.dart';
import 'package:video_encoder_plus/src/native/bindings.dart';
import 'package:video_encoder_plus/src/native/codes.dart';

/// An image decoded to premultiplied RGBA, row 0 at the top.
typedef DecodedImage = ({int width, int height, Uint8List rgba});

/// Decodes image files into frames, for the command-line tool.
abstract final class ImageLoader() {
  /// Decodes [path] with its EXIF orientation applied. With [width] and
  /// [height] the picture is scaled to cover that size and centred (the
  /// overflow is cropped); with 0 it keeps its own size, scaled down to
  /// fit [EncoderConfig.maxDimension]. Larger sizes are refused.
  ///
  /// Uses ImageIO on Apple platforms, unless [backend] is
  /// [EncoderBackend.ffmpeg]; a system ffmpeg elsewhere.
  static Future<DecodedImage> load(
    String path, {
    int width = 0,
    int height = 0,
    EncoderBackend backend = .auto,
  }) async {
    if (width < 0 ||
        height < 0 ||
        width > EncoderConfig.maxDimension ||
        height > EncoderConfig.maxDimension) {
      throw VideoEncoderException(
        .argument,
        'picture size must be 0 to $_max (got ${width}x$height)',
      );
    }
    final apple = Platform.isMacOS || Platform.isIOS;
    if (apple && backend != .ffmpeg) return _native(path, width, height);
    if (backend == .native) {
      throw const VideoEncoderException(
        .unsupported,
        'no native image decoder on this platform',
      );
    }
    return await _ffmpeg(path, width, height);
  }

  static DecodedImage _native(String path, int width, int height) {
    final arena = Arena();
    try {
      final outWidth = arena<Int32>();
      final outHeight = arena<Int32>();
      final outCode = arena<Int32>();
      final pixels = vep_image_load(
        path.toNativeUtf8(allocator: arena),
        width,
        height,
        outWidth,
        outHeight,
        outCode,
      );
      if (pixels == nullptr) {
        final code = errorCodeOf(outCode.value);
        throw VideoEncoderException(
          code,
          code == .io ? 'cannot read $path' : 'cannot decode $path',
        );
      }
      final bytes = outWidth.value * outHeight.value * 4;
      final rgba = Uint8List.fromList(pixels.asTypedList(bytes));
      vep_buffer_free(pixels);
      return (width: outWidth.value, height: outHeight.value, rgba: rgba);
    } finally {
      arena.releaseAll();
    }
  }

  // ffmpeg writes one PAM picture: a text header with the size, then
  // straight RGBA, premultiplied here to match ImageIO.
  static Future<DecodedImage> _ffmpeg(
    String path,
    int width,
    int height,
  ) async {
    if (!File(path).existsSync()) {
      throw VideoEncoderException(.io, 'no such file: $path');
    }
    final tool = await FfmpegTool.find();
    final result = await Process.run(tool.executable, [
      '-hide_banner',
      '-loglevel',
      'error',
      '-nostdin',
      ...ffmpegInputProtocols,
      '-i',
      ffmpegFile(path),
      '-vf',
      if (width > 0 && height > 0) _cover(width, height) else _fit,
      '-frames:v',
      '1',
      '-f',
      'image2pipe',
      '-c:v',
      'pam',
      '-pix_fmt',
      'rgba',
      'pipe:1',
    ], stdoutEncoding: null);
    final bytes = Uint8List.fromList(result.stdout as List<int>);
    final header = _pamHeader(bytes);
    if (result.exitCode != 0 || header == null) {
      throw VideoEncoderException(
        .argument,
        'cannot decode $path: ${'${result.stderr}'.trim()}',
      );
    }
    final rgba = Uint8List.sublistView(
      bytes,
      header.offset,
      header.offset + header.width * header.height * 4,
    );
    for (var i = 0; i < rgba.length; i += 4) {
      final alpha = rgba[i + 3];
      if (alpha == 255) continue;
      for (var c = 0; c < 3; c++) {
        rgba[i + c] = (rgba[i + c] * alpha + 127) ~/ 255;
      }
    }
    return (width: header.width, height: header.height, rgba: rgba);
  }

  static const int _max = EncoderConfig.maxDimension;

  // Own size, scaled down to fit the largest accepted dimension.
  static const _fit =
      "scale=w='min(iw,$_max)':h='min(ih,$_max)'"
      ':force_original_aspect_ratio=decrease';

  static String _cover(int width, int height) =>
      'scale=$width:$height:force_original_aspect_ratio=increase,'
      'crop=$width:$height';

  static ({int width, int height, int offset})? _pamHeader(Uint8List bytes) {
    const end = 'ENDHDR\n';
    final text = String.fromCharCodes(
      bytes.sublist(0, bytes.length.clamp(0, 256)),
    );
    final stop = text.indexOf(end);
    if (!text.startsWith('P7\n') || stop < 0) return null;
    int? field(String name) => int.tryParse(
      RegExp(
            '^$name (\\d+)\$',
            multiLine: true,
          ).firstMatch(text.substring(0, stop))?.group(1) ??
          '',
    );
    final width = field('WIDTH');
    final height = field('HEIGHT');
    final offset = stop + end.length;
    if (width == null || height == null || field('DEPTH') != 4) return null;
    if (bytes.length < offset + width * height * 4) return null;
    return (width: width, height: height, offset: offset);
  }
}
