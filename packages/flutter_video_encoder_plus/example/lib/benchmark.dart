import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/services.dart';
import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';
import 'package:video_encoder_benchmark/scene.dart';
import 'package:video_encoder_plus/benchmark.dart';

/// One benchmark case: a picture size and how many frames to make.
class const BenchmarkCase({
  /// Short label, e.g. `1080x1920`.
  required final String label,

  /// Logical size of the scene.
  required final ui.Size size,

  /// Exported pixels per logical pixel.
  final double pixelRatio = 3,

  /// Frames timed (after [warmup]).
  final int frames = 150,

  /// Frames made first and not timed.
  final int warmup = 10,
}) {
  /// Creates a [BenchmarkCase].
  this;

  /// Width of the exported frame, in pixels.
  int get width => (size.width * pixelRatio).round();

  /// Height of the exported frame, in pixels.
  int get height => (size.height * pixelRatio).round();
}

/// Median, 90th percentile and mean of one stage, in milliseconds.
class const StageStats(
  final double median,
  final double p90,
  final double mean,
) {
  /// Creates [StageStats].
  this;

  /// Stats of [samples] (milliseconds).
  factory of(List<double> samples) {
    final sorted = [...samples]..sort();
    double at(double q) => sorted[((sorted.length - 1) * q).round()];
    final mean = sorted.fold<double>(0, (a, b) => a + b) / sorted.length;
    return StageStats(at(.5), at(.9), mean);
  }

  /// As JSON, rounded to 0.01 ms.
  Map<String, double> toJson() => {
    'median': _round(median),
    'p90': _round(p90),
    'mean': _round(mean),
  };

  static double _round(double value) => (value * 100).round() / 100;
}

/// Result of one [BenchmarkCase].
class const BenchmarkResult({
  required final BenchmarkCase benchmarkCase,
  required final Map<String, StageStats> stages,
  required final Map<String, double> totals,
}) {
  /// Creates a [BenchmarkResult].
  this;

  /// As JSON.
  Map<String, Object> toJson() => {
    'case': benchmarkCase.label,
    'width': benchmarkCase.width,
    'height': benchmarkCase.height,
    'frames': benchmarkCase.frames,
    'stages_ms': {
      for (final MapEntry(:key, :value) in stages.entries) key: value.toJson(),
    },
    'totals_ms': {
      for (final MapEntry(:key, :value) in totals.entries)
        key: StageStats._round(value),
    },
  };
}

/// Times each stage of turning a widget into encoder input:
///
/// - `paint`: build, layout and paint of the off-screen tree;
/// - `to_image`: `RepaintBoundary.toImage` (rasterisation);
/// - `to_byte_data`: GPU readback to RGBA bytes in Dart;
/// - `sync_image_and_bytes`: `toImageSync` + `toByteData` together;
/// - `method_channel`: sending the bytes over a method channel to a
///   native stub that drops them (what a channel plugin pays);
/// - `ffi_copy` / `ffi_bgra`: copying the bytes into native memory
///   through FFI, plain or converting to BGRA.
///
/// Then the whole loop twice, as wall time: `serial` (each frame waits
/// for its channel send, as today) and `pipelined` (frame N+1 is made
/// while frame N is in the channel, at most 2 in flight) and `encoded`
/// (each frame goes to the FFI [VideoEncoder], which writes an MP4).
class Benchmark() {
  /// Creates a [Benchmark].
  this;

  static const _channel = MethodChannel('benchmark/sink');

  /// Skips the `toImageSync` stage (`--dart-define=SKIP_SYNC=true`).
  static const skipSync = bool.fromEnvironment('SKIP_SYNC');

  /// Runs [benchmarkCase]; [onStage] gets a progress label.
  Future<BenchmarkResult> run(
    BenchmarkCase benchmarkCase, {
    void Function(String)? onStage,
  }) async {
    final samples = <String, List<double>>{};
    void add(String stage, Stopwatch watch) =>
        (samples[stage] ??= []).add(watch.elapsedMicroseconds / 1000);
    final renderer = OffscreenRenderer(
      size: benchmarkCase.size,
      pixelRatio: benchmarkCase.pixelRatio,
    );
    final buffer = NativeFrameBuffer(benchmarkCase.width, benchmarkCase.height);
    final total = benchmarkCase.warmup + benchmarkCase.frames;
    double t(int index) => index / (total - 1);
    try {
      onStage?.call('${benchmarkCase.label}: stages');
      for (var index = 0; index < total; index++) {
        final timed = index >= benchmarkCase.warmup;
        final watch = Stopwatch()..start();
        renderer.paint(BenchmarkScene(t: t(index), size: benchmarkCase.size));
        if (timed) add('paint', watch);

        watch.reset();
        final image = await renderer.toImage();
        if (timed) add('to_image', watch);

        watch.reset();
        final bytes = await _bytes(image);
        if (timed) add('to_byte_data', watch);

        watch.reset();
        await _channel.invokeMethod<int>('append', {'rgba': bytes});
        if (timed) add('method_channel', watch);

        watch.reset();
        buffer.copy(bytes);
        if (timed) add('ffi_copy', watch);

        watch.reset();
        buffer.copyAsBgra(bytes);
        if (timed) add('ffi_bgra', watch);

        if (skipSync) continue;
        renderer.paint(BenchmarkScene(t: t(index), size: benchmarkCase.size));
        watch.reset();
        final sync = renderer.toImageSync();
        await _bytes(sync);
        if (timed) add('sync_image_and_bytes', watch);
      }

      onStage?.call('${benchmarkCase.label}: serial loop');
      final serial = Stopwatch()..start();
      for (var index = 0; index < benchmarkCase.frames; index++) {
        final bytes = await _frame(renderer, benchmarkCase, t(index));
        await _channel.invokeMethod<int>('append', {'rgba': bytes});
      }
      serial.stop();

      onStage?.call('${benchmarkCase.label}: pipelined loop');
      final pipelined = Stopwatch()..start();
      final inFlight = Queue<Future<void>>();
      for (var index = 0; index < benchmarkCase.frames; index++) {
        final bytes = await _frame(renderer, benchmarkCase, t(index));
        if (inFlight.length >= 2) await inFlight.removeFirst();
        inFlight.add(_channel.invokeMethod<int>('append', {'rgba': bytes}));
      }
      await Future.wait(inFlight);
      pipelined.stop();

      onStage?.call('${benchmarkCase.label}: encoded loop');
      final path =
          '${Directory.systemTemp.path}/bench_${benchmarkCase.label}.mp4';
      final encoded = Stopwatch()..start();
      final encoder = await VideoEncoder.open(
        path: path,
        config: EncoderConfig(
          width: benchmarkCase.width,
          height: benchmarkCase.height,
          bitrate: 8000000,
        ),
      );
      for (var index = 0; index < benchmarkCase.frames; index++) {
        final bytes = await _frame(renderer, benchmarkCase, t(index));
        await encoder.addFrame(
          bytes,
          at: Duration(microseconds: index * 1000000 ~/ 30),
        );
      }
      await encoder.finish();
      encoded.stop();
      final fileBytes = File(path).lengthSync();
      File(path).deleteSync();

      return BenchmarkResult(
        benchmarkCase: benchmarkCase,
        stages: {
          for (final MapEntry(:key, :value) in samples.entries)
            key: StageStats.of(value),
        },
        totals: {
          'serial': serial.elapsedMicroseconds / 1000,
          'pipelined': pipelined.elapsedMicroseconds / 1000,
          'encoded': encoded.elapsedMicroseconds / 1000,
          'encoded_file_kb': fileBytes / 1024,
        },
      );
    } finally {
      buffer.free();
      renderer.dispose();
    }
  }

  static Future<Uint8List> _frame(
    OffscreenRenderer renderer,
    BenchmarkCase benchmarkCase,
    double t,
  ) async {
    renderer.paint(BenchmarkScene(t: t, size: benchmarkCase.size));
    final image = await renderer.toImage();
    return await _bytes(image);
  }

  static Future<Uint8List> _bytes(ui.Image image) async {
    try {
      final data = await image.toByteData();
      return data!.buffer.asUint8List();
    } finally {
      image.dispose();
    }
  }
}
