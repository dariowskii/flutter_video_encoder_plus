import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';
import 'package:video_encoder_benchmark/scene.dart';

/// Measures what an export costs the app on screen
/// (`--dart-define=JANK=true`): app frames during a
/// [WidgetVideo.render], the longest synchronous blocks of one video
/// frame, and how long `VideoEncoder.open` blocks.
///
/// Keep an animation on screen while it runs, so frames are wanted.
Future<Map<String, Object>> measureJank({
  Duration? frameBudget,
  int frames = 150,
}) async {
  const size = Size(360, 640);
  const pixelRatio = 3.0;
  final folder = Directory.systemTemp.createTempSync('jank');
  try {
    debugPrint('JANK phase export');
    final export = await _export(folder, size, pixelRatio, frames, frameBudget);
    debugPrint('JANK phase sync_blocks');
    final blocks = await _syncBlocks(folder, size, pixelRatio);
    debugPrint('JANK phase open');
    final open = await _open(folder);
    return {'export': export, 'sync_blocks_ms': blocks, 'open_ms': open};
  } finally {
    folder.deleteSync(recursive: true);
  }
}

double _ms(Duration d) => (d.inMicroseconds / 10).round() / 100;

Map<String, double> _stats(List<double> values) {
  if (values.isEmpty) return {};
  final sorted = [...values]..sort();
  double at(double q) => sorted[((sorted.length - 1) * q).round()];
  double round(double v) => (v * 100).round() / 100;
  return {'median': round(at(.5)), 'p90': round(at(.9)), 'max': sorted.last};
}

Future<Map<String, Object>> _export(
  Directory folder,
  Size size,
  double pixelRatio,
  int frames,
  Duration? frameBudget,
) async {
  final binding = SchedulerBinding.instance;
  final timings = <ui.FrameTiming>[];
  void onTimings(List<ui.FrameTiming> list) => timings.addAll(list);
  binding.addTimingsCallback(onTimings);
  final watch = Stopwatch()..start();
  final dispatcher = ui.PlatformDispatcher.instance;
  final firstFrame = dispatcher.frameData.frameNumber;
  await WidgetVideo.render(
    path: '${folder.path}/export.mp4',
    size: size,
    pixelRatio: pixelRatio,
    duration: Duration(milliseconds: frames * 1000 ~/ 30),
    builder: (t) => BenchmarkScene(
      t: t.inMicroseconds / (frames * 1000000 / 30),
      size: size,
    ),
  );
  watch.stop();
  final lastFrameDuringExport = dispatcher.frameData.frameNumber;
  // Timings arrive in batches: let the last ones in.
  await Future<void>.delayed(const Duration(milliseconds: 500));
  binding.removeTimingsCallback(onTimings);
  // Only frames that started during the export.
  final lastFrame = lastFrameDuringExport;
  timings.retainWhere(
    (t) => t.frameNumber > firstFrame && t.frameNumber <= lastFrame,
  );

  final refresh = ui.PlatformDispatcher.instance.views.first.display
      .refreshRate;
  final budgetMs = 1000 / refresh;
  final starts = [
    for (final t in timings) t.timestampInMicroseconds(.vsyncStart) / 1000,
  ]..sort();
  final gaps = [
    for (var i = 1; i < starts.length; i++) starts[i] - starts[i - 1],
  ];
  final builds = [for (final t in timings) _ms(t.buildDuration)];
  final rasters = [for (final t in timings) _ms(t.rasterDuration)];
  final exportMs = watch.elapsedMilliseconds;
  return {
    'frame_budget_ms': ?frameBudget?.inMilliseconds,
    'export_ms': exportMs,
    'refresh_hz': refresh.round(),
    'app_frames': timings.length,
    'app_fps': (timings.length * 1000 / exportMs).round(),
    'gap_ms': _stats(gaps),
    'gaps_over_2_budgets': gaps.where((g) => g > 2 * budgetMs).length,
    'build_ms': _stats(builds),
    'raster_ms': _stats(rasters),
  };
}

/// One video frame as WidgetVideo makes it, timing the parts that hold
/// the isolate: paint (build, layout, paint) and addFrame up to its
/// first await (the copy into native memory).
Future<Map<String, Object>> _syncBlocks(
  Directory folder,
  Size size,
  double pixelRatio,
) async {
  final renderer = OffscreenRenderer(size: size, pixelRatio: pixelRatio);
  final encoder = await VideoEncoder.open(
    path: '${folder.path}/blocks.mp4',
    config: EncoderConfig(width: renderer.width, height: renderer.height),
  );
  final paint = <double>[];
  final append = <double>[];
  final readback = <double>[];
  try {
    for (var i = 0; i < 60; i++) {
      final watch = Stopwatch()..start();
      renderer.paint(BenchmarkScene(t: i / 59, size: size));
      paint.add(watch.elapsedMicroseconds / 1000);
      final image = await renderer.toImage();
      watch.reset();
      final data = await image.toByteData();
      readback.add(watch.elapsedMicroseconds / 1000);
      image.dispose();
      final bytes = data!.buffer.asUint8List();
      watch.reset();
      final pending = encoder.addFrame(
        bytes,
        at: Duration(milliseconds: i * 33),
      );
      append.add(watch.elapsedMicroseconds / 1000);
      await pending;
    }
    await encoder.finish();
  } finally {
    renderer.dispose();
  }
  return {
    'paint': _stats(paint),
    'add_frame_sync': _stats(append),
    'to_byte_data_wall': _stats(readback),
  };
}

/// How long `VideoEncoder.open` takes, without and with an audio file.
Future<Map<String, Object>> _open(Directory folder) async {
  final wav = File('${folder.path}/tone.wav')..writeAsBytesSync(_wav(5));
  Future<double> time(String name, {String? audioFile}) async {
    final watch = Stopwatch()..start();
    final encoder = await VideoEncoder.open(
      path: '${folder.path}/$name.mp4',
      config: const EncoderConfig(width: 1080, height: 1920),
      audioFile: audioFile,
    );
    final ms = watch.elapsedMicroseconds / 1000;
    await encoder.cancel();
    return (ms * 100).round() / 100;
  }

  return {
    'plain': await time('plain'),
    'audio_file': await time('audio', audioFile: wav.path),
  };
}

/// [seconds] of a 440 Hz mono tone as a 44.1 kHz 16-bit WAV file.
Uint8List _wav(int seconds) {
  const rate = 44100;
  final samples = rate * seconds;
  final bytes = ByteData(44 + samples * 2);
  void ascii(int offset, String text) {
    for (var i = 0; i < text.length; i++) {
      bytes.setUint8(offset + i, text.codeUnitAt(i));
    }
  }

  ascii(0, 'RIFF');
  bytes.setUint32(4, 36 + samples * 2, .little);
  ascii(8, 'WAVEfmt ');
  bytes
    ..setUint32(16, 16, .little)
    ..setUint16(20, 1, .little)
    ..setUint16(22, 1, .little)
    ..setUint32(24, rate, .little)
    ..setUint32(28, rate * 2, .little)
    ..setUint16(32, 2, .little)
    ..setUint16(34, 16, .little);
  ascii(36, 'data');
  bytes.setUint32(40, samples * 2, .little);
  for (var i = 0; i < samples; i++) {
    final v = (math.sin(2 * math.pi * 440 * i / rate) * 8000).round();
    bytes.setInt16(44 + i * 2, v, .little);
  }
  return bytes.buffer.asUint8List();
}
