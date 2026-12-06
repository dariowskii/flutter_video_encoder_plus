import 'dart:io';
import 'dart:typed_data';

import 'package:video_encoder_plus/video_encoder_plus.dart';

/// Writes small known videos with synthetic frames (no `toImage`), for
/// checking a backend's output on the host with ffprobe. Returns the
/// paths written; the files stay in the temporary folder.
Future<List<String>> encodeSmoke() async {
  final folder = Directory.systemTemp.path;
  Uint8List solid(int width, int height, int r, int g, int b) {
    final bytes = Uint8List(width * height * 4);
    for (var i = 0; i < bytes.length; i += 4) {
      bytes
        ..[i] = r
        ..[i + 1] = g
        ..[i + 2] = b
        ..[i + 3] = 255;
    }
    return bytes;
  }

  final paths = <String>[];

  // Red, green, blue for a second each, then the blue held to 5 s.
  for (final (width, height) in const [(1080, 1920), (1080, 1350)]) {
    final path = '$folder/smoke_colours_${width}x$height.mp4';
    final encoder = VideoEncoder.open(
      path: path,
      config: EncoderConfig(width: width, height: height),
    );
    await encoder.addFrame(solid(width, height, 255, 0, 0), at: .zero);
    await encoder.addFrame(
      solid(width, height, 0, 255, 0),
      at: const Duration(seconds: 1),
    );
    await encoder.addFrame(
      solid(width, height, 0, 0, 255),
      at: const Duration(seconds: 2),
    );
    paths.add(await encoder.finish(end: const Duration(seconds: 5)));
  }

  // 150 frames at 30 fps: exactly 5 s.
  const width = 320;
  const height = 240;
  final steady = VideoEncoder.open(
    path: '$folder/smoke_150.mp4',
    config: const EncoderConfig(width: width, height: height),
  );
  for (var i = 0; i < 150; i++) {
    await steady.addFrame(
      solid(width, height, i, 255 - i, 128),
      at: Duration(microseconds: i * 1000000 ~/ 30),
    );
  }
  paths.add(await steady.finish());

  // Main profile: shows whether the encoder honours the profile asked.
  final main = VideoEncoder.open(
    path: '$folder/smoke_main.mp4',
    config: const EncoderConfig(width: width, height: height, profile: .main),
  );
  await main.addFrame(solid(width, height, 9, 9, 9), at: .zero);
  paths.add(await main.finish(end: const Duration(seconds: 1)));

  // Top half white, bottom half black: catches a flipped picture.
  final split = Uint8List(width * height * 4);
  for (var i = 0; i < width * height * 2; i++) {
    split[i] = 255;
  }
  for (var i = 3; i < split.length; i += 4) {
    split[i] = 255;
  }
  final orientation = VideoEncoder.open(
    path: '$folder/smoke_orientation.mp4',
    config: const EncoderConfig(width: width, height: height),
  );
  await orientation.addFrame(split, at: .zero);
  paths.add(await orientation.finish(end: const Duration(seconds: 1)));

  // Cancel: no file left.
  final cancelled = VideoEncoder.open(
    path: '$folder/smoke_cancelled.mp4',
    config: const EncoderConfig(width: width, height: height),
  );
  await cancelled.addFrame(solid(width, height, 1, 2, 3), at: .zero);
  await cancelled.cancel();
  if (File('$folder/smoke_cancelled.mp4').existsSync()) {
    throw StateError('cancel left a file');
  }
  return paths;
}
