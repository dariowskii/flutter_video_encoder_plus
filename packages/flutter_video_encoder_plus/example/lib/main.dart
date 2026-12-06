import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:material_ui/material_ui.dart';
import 'package:video_encoder_benchmark/benchmark.dart';
import 'package:video_encoder_benchmark/crash.dart';
import 'package:video_encoder_benchmark/jank.dart';
import 'package:video_encoder_benchmark/smoke.dart';
import 'package:video_encoder_plus/benchmark.dart';

/// Phase 0 benchmark: times each stage of turning a widget into
/// encoder input, on the device it runs on. Results are printed as
/// `BENCH {json}` lines and shown on screen.
void main() => runApp(const BenchmarkApp());

/// Runs only [encodeSmoke] (`--dart-define=SMOKE=true`).
const smokeOnly = bool.fromEnvironment('SMOKE');

/// Renders one variant with [renderVariant] (`--dart-define=CRASH=x`).
const crashVariant = String.fromEnvironment('CRASH');

/// Runs only [measureJank] (`--dart-define=JANK=true`).
const jankOnly = bool.fromEnvironment('JANK');

/// Cases run, in order.
const cases = [
  BenchmarkCase(label: '1080x1920', size: Size(360, 640)),
  BenchmarkCase(label: '1080x1350', size: Size(360, 450)),
];

/// The benchmark app.
class const BenchmarkApp({super.key}) extends StatefulWidget {
  /// Creates a [BenchmarkApp].
  this;

  @override
  State<BenchmarkApp> createState() => _BenchmarkAppState();
}

class _BenchmarkAppState() extends State<BenchmarkApp> {
  final _lines = <String>[];
  var _running = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  void _log(String line) {
    debugPrint(line);
    if (mounted) setState(() => _lines.add(line));
  }

  Future<void> _run() async {
    if (_running) return;
    setState(() {
      _running = true;
      _lines.clear();
    });
    final device = {
      'os': Platform.operatingSystem,
      'os_version': Platform.operatingSystemVersion,
      'mode': kReleaseMode
          ? 'release'
          : kProfileMode
          ? 'profile'
          : 'debug',
      'backend': NativeProbe.backend,
      'abi': NativeProbe.abiVersion,
      'h264_1080x1920': NativeProbe.h264Available(1080, 1920),
      'h264_1080x1350': NativeProbe.h264Available(1080, 1350),
    };
    _log('BENCH ${jsonEncode({'device': device})}');
    try {
      if (crashVariant.isNotEmpty) {
        final result = await renderVariant(crashVariant);
        _log('BENCH ${jsonEncode({'crash': crashVariant, 'result': result})}');
        _log('BENCH {"done":true}');
        return;
      }
      if (jankOnly) {
        _log('BENCH ${jsonEncode({'jank': await measureJank()})}');
        _log('BENCH {"done":true}');
        return;
      }
      if (smokeOnly) {
        final paths = await encodeSmoke();
        _log('BENCH ${jsonEncode({'smoke': paths})}');
        return;
      }
      for (final benchmarkCase in cases) {
        final result = await Benchmark().run(benchmarkCase, onStage: _log);
        _log('BENCH ${jsonEncode(result.toJson())}');
      }
      _log('BENCH {"done":true}');
    } on Object catch (error, stack) {
      _log('BENCH ${jsonEncode({'error': '$error', 'stack': '$stack'})}');
    } finally {
      if (mounted) setState(() => _running = false);
    }
  }

  @override
  Widget build(BuildContext context) => MaterialApp(
    home: Scaffold(
      appBar: AppBar(
        title: const Text('video_encoder_plus · Phase 0'),
        actions: [
          IconButton(
            onPressed: _running ? null : _run,
            icon: const Icon(Icons.refresh),
            tooltip: 'Run again',
          ),
        ],
      ),
      body: ListView(
        padding: const .all(16),
        children: [
          if (_running) const LinearProgressIndicator(),
          for (final line in _lines)
            Padding(
              padding: const .only(bottom: 8),
              child: SelectableText(
                line,
                style: const TextStyle(fontFamily: 'monospace', fontSize: 11),
              ),
            ),
        ],
      ),
    ),
  );
}
