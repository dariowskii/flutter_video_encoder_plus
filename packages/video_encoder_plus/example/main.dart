// A command-line example: it reports with print.
// ignore_for_file: avoid_print

// Writes slideshow.mp4: three colours, each held for its own time, with
// a 440 Hz tone. Run with `dart run example/main.dart`.
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:video_encoder_plus/video_encoder_plus.dart';

Future<void> main() async {
  const width = 640;
  const height = 360;
  const audio = AudioConfig(sampleRate: 48000, channels: 1);
  final encoder = await VideoEncoder.open(
    path: 'slideshow.mp4',
    config: const EncoderConfig(width: width, height: height, audio: audio),
  );
  try {
    // Each frame is shown from its time until the next one.
    final slides = [
      (Duration.zero, [230, 57, 70]),
      (const Duration(seconds: 1), [244, 162, 97]),
      (const Duration(milliseconds: 2500), [42, 157, 143]),
    ];
    for (final (at, [r, g, b]) in slides) {
      await encoder.addFrame(_solid(width, height, r, g, b), at: at);
      // One second of tone per slide, pushed in step with the frames.
      await encoder.addAudio(_tone(audio.sampleRate, seconds: 1));
    }
    // The last slide is held until 4 s.
    final path = await encoder.finish(end: const Duration(seconds: 4));
    print('wrote $path');
  } on Object {
    await encoder.cancel(); // deletes the partial file
    rethrow;
  }
}

/// A frame of one colour: width × height × 4 bytes of RGBA.
Uint8List _solid(int width, int height, int r, int g, int b) {
  final rgba = Uint8List(width * height * 4);
  for (var i = 0; i < rgba.length; i += 4) {
    rgba
      ..[i] = r
      ..[i + 1] = g
      ..[i + 2] = b
      ..[i + 3] = 255;
  }
  return rgba;
}

/// [seconds] of a quiet 440 Hz sine, mono 16-bit PCM.
Int16List _tone(int sampleRate, {required int seconds}) => Int16List.fromList([
  for (var i = 0; i < sampleRate * seconds; i++)
    (math.sin(2 * math.pi * 440 * i / sampleRate) * 6000).round(),
]);
