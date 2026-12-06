import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';
import 'package:material_ui/material_ui.dart';
// The padding check forces the fallback through the native encoder's
// test flag, which the public API does not expose.
// ignore: implementation_imports
import 'package:video_encoder_plus/src/native/bindings.dart';
// Same reason: NativeVideoEncoder.open takes the test flags.
// ignore: implementation_imports
import 'package:video_encoder_plus/src/native/native_encoder.dart';

/// Writes small known videos (synthetic frames, and one widget), for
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
    final encoder = await VideoEncoder.open(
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
  final steady = await VideoEncoder.open(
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
  final main = await VideoEncoder.open(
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
  final orientation = await VideoEncoder.open(
    path: '$folder/smoke_orientation.mp4',
    config: const EncoderConfig(width: width, height: height),
  );
  await orientation.addFrame(split, at: .zero);
  paths.add(await orientation.finish(end: const Duration(seconds: 1)));

  // Padding (Android): forced, 1080x1350 becomes 1088x1360 with the
  // frame at the top left and its edge repeated.
  if (Platform.isAndroid) {
    final padded = NativeVideoEncoder.open(
      path: '$folder/smoke_padded.mp4',
      config: const EncoderConfig(width: 1080, height: 1350),
      audioFile: null,
      slots: 3,
      flags: vepFlagForceAlign,
    );
    if (padded.outputSize != (width: 1088, height: 1360)) {
      throw StateError('padded size ${padded.outputSize}');
    }
    // Black frame with a white last row and column, to see the edge.
    final frame = solid(1080, 1350, 0, 0, 0);
    for (var y = 0; y < 1350; y++) {
      for (var x = 0; x < 1080; x++) {
        if (x == 1079 || y == 1349) {
          final i = (y * 1080 + x) * 4;
          frame
            ..[i] = 255
            ..[i + 1] = 255
            ..[i + 2] = 255;
        }
      }
    }
    await padded.addFrame(frame, at: .zero);
    paths.add(await padded.finish(end: const Duration(seconds: 1)));
  }

  // A widget over time through WidgetVideo: top half white, bottom red,
  // green, then blue, one second each.
  paths.add(
    await WidgetVideo.render(
      path: '$folder/smoke_widget.mp4',
      size: const Size(360, 640),
      pixelRatio: 3,
      duration: const Duration(seconds: 3),
      builder: (t) => Column(
        crossAxisAlignment: .stretch,
        children: [
          const Expanded(child: ColoredBox(color: Color(0xFFFFFFFF))),
          Expanded(
            child: ColoredBox(
              color: switch (t.inMilliseconds) {
                < 1000 => const Color(0xFFFF0000),
                < 2000 => const Color(0xFF00FF00),
                _ => const Color(0xFF0000FF),
              },
            ),
          ),
        ],
      ),
    ),
  );

  // Cancel: no file left.
  final cancelled = await VideoEncoder.open(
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
