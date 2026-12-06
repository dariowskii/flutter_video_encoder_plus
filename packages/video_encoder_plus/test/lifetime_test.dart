@TestOn('mac-os')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

// What happens to native encoders their owner never ends: an encoder
// left open (L4) and an isolate killed while encoding (L3).
const _width = 64;
const _height = 48;
const _config = EncoderConfig(width: _width, height: _height);

/// Runs test/tool/abandon.dart in its own process, waits for `ready`.
Future<Process> _start(String mode, String folder) async {
  final process = await Process.start(Platform.resolvedExecutable, [
    'run',
    'test/tool/abandon.dart',
    mode,
    folder,
  ]);
  final ready = Completer<void>();
  process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen(
    (line) {
      if (line == 'ready' && !ready.isCompleted) ready.complete();
    },
  );
  process.stderr.drain<void>().ignore();
  await ready.future.timeout(const Duration(minutes: 3));
  return process;
}

/// Encodes frames until killed; sends `true` once the first is added.
Future<void> _encodeForever((SendPort, String) message) async {
  final (started, path) = message;
  final encoder = await VideoEncoder.open(
    path: path,
    config: _config,
    backend: .native,
  );
  final frame = Uint8List(_width * _height * 4);
  for (var i = 0; ; i++) {
    await encoder.addFrame(frame, at: Duration(milliseconds: i * 33));
    if (i == 0) started.send(true);
  }
}

void main() {
  test(
    'an encoder left open keeps its process alive; cancel lets it exit',
    () async {
      final folder = Directory.systemTemp.createTempSync('vep_abandon');
      addTearDown(() => folder.deleteSync(recursive: true));
      final cancelled = await _start('cancel', folder.path);
      expect(await cancelled.exitCode.timeout(const Duration(seconds: 30)), 0);

      final abandoned = await _start('abandon', folder.path);
      final exited = await abandoned.exitCode
          .then<int?>((code) => code)
          .timeout(const Duration(seconds: 3), onTimeout: () => null);
      expect(exited, isNull, reason: 'documented: finish or cancel');
      abandoned.kill(ProcessSignal.sigkill);
      await abandoned.exitCode;
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test('killing an isolate while it encodes does not crash', () async {
    final folder = Directory.systemTemp.createTempSync('vep_kill');
    addTearDown(() => folder.deleteSync(recursive: true));
    for (var round = 0; round < 5; round++) {
      final started = ReceivePort();
      final isolate = await Isolate.spawn(_encodeForever, (
        started.sendPort,
        '${folder.path}/killed_$round.mp4',
      ));
      await started.first;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      isolate.kill(priority: Isolate.immediate);
    }
    // Late callbacks of the dead encoders land now, if at all.
    await Future<void>.delayed(const Duration(seconds: 2));
    // This process still encodes.
    final path = '${folder.path}/after.mp4';
    final encoder = await VideoEncoder.open(
      path: path,
      config: _config,
      backend: .native,
    );
    await encoder.addFrame(Uint8List(_width * _height * 4), at: Duration.zero);
    expect(await encoder.finish(end: const Duration(seconds: 1)), path);
  });
}
