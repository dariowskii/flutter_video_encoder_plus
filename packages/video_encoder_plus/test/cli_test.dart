@TestOn('mac-os')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/src/cli.dart';

// The command-line tool, run in-process on both backends; files are
// checked with ffprobe (Homebrew).
const _ffprobe = '/opt/homebrew/bin/ffprobe';
const _ffmpeg = '/opt/homebrew/bin/ffmpeg';

final bool _tools = File(_ffprobe).existsSync() && File(_ffmpeg).existsSync();

/// Writes a [width]x[height] PNG of one [colour] (an ffmpeg colour).
void _picture(String path, String colour, {int width = 64, int height = 48}) {
  final result = Process.runSync(_ffmpeg, [
    '-v',
    'error',
    '-y',
    '-f',
    'lavfi',
    '-i',
    'color=$colour:s=${width}x$height',
    '-frames:v',
    '1',
    path,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

const _entries =
    'stream=codec_type,codec_name,width,height,nb_read_packets,duration'
    ':format=duration';

/// codec_type → stream, and 'format', from ffprobe.
Map<String, Map<String, Object?>> _probe(String path) {
  final result = Process.runSync(_ffprobe, [
    '-v',
    'error',
    '-count_packets',
    '-show_entries',
    _entries,
    '-of',
    'json',
    path,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  final json = jsonDecode(result.stdout as String) as Map<String, Object?>;
  return {
    for (final s in (json['streams']! as List).cast<Map<String, Object?>>())
      s['codec_type']! as String: s,
    'format': json['format']! as Map<String, Object?>,
  };
}

double _duration(Map<String, Object?> entry) =>
    double.parse(entry['duration']! as String);

void main() {
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('vep_cli'));
  tearDown(() => folder.deleteSync(recursive: true));
  String out(String name) => '${folder.path}/$name';

  Future<(int, String)> run(
    List<String> arguments, {
    Stream<List<int>>? input,
  }) async {
    final log = StringBuffer();
    final code = await runCli(arguments, input: input, log: log);
    return (code, '$log');
  }

  for (final backend in ['native', 'ffmpeg']) {
    group('cli $backend', skip: _tools ? false : 'ffmpeg not installed', () {
      test('a manifest: each picture for its duration', () async {
        _picture(out('a.png'), 'red');
        _picture(out('b.png'), 'blue');
        File(out('slides.json')).writeAsStringSync(
          jsonEncode([
            {'file': 'a.png', 'duration': 1.5},
            {'file': 'b.png', 'duration': 2},
          ]),
        );
        final (code, log) = await run([
          '--manifest',
          out('slides.json'),
          '--backend',
          backend,
          '-o',
          out('slides.mp4'),
        ]);
        expect(code, 0, reason: log);
        final probe = _probe(out('slides.mp4'));
        expect(probe['video']!['width'], 64); // the first picture's size
        expect(probe['video']!['height'], 48);
        expect(_duration(probe['format']!), closeTo(3.5, .05));
      });

      test('a pattern at --fps, scaled to --size, with audio', () async {
        for (var i = 0; i < 6; i++) {
          _picture(out('f$i.png'), i.isEven ? 'white' : 'black');
        }
        _picture(out('skip.jpg'), 'green'); // does not match
        final audio = Process.runSync(_ffmpeg, [
          '-v',
          'error',
          '-f',
          'lavfi',
          '-i',
          'sine=frequency=440:duration=5',
          out('tone.m4a'),
        ]);
        expect(audio.exitCode, 0, reason: '${audio.stderr}');
        final (code, log) = await run([
          '--images',
          out('f*.png'),
          '--fps',
          '6',
          '--size',
          '32x32',
          '--audio',
          out('tone.m4a'),
          '--backend',
          backend,
          '-o',
          out('frames.mp4'),
        ]);
        expect(code, 0, reason: log);
        final probe = _probe(out('frames.mp4'));
        expect(probe['video']!['width'], 32);
        expect(probe['video']!['nb_read_packets'], '6');
        expect(_duration(probe['format']!), closeTo(1, .05));
        expect(_duration(probe['audio']!), closeTo(1, .1));
      });

      test('raw RGBA from stdin, held to --duration', () async {
        Uint8List frame(int level) =>
            Uint8List(16 * 8 * 4)..fillRange(0, 16 * 8 * 4, level);
        final (code, log) = await run(
          [
            '--raw',
            '--size',
            '16x8',
            '--fps',
            '10',
            '--duration',
            '2',
            '--backend',
            backend,
            '-o',
            out('raw.mov'),
          ],
          // Frames cut across chunks on purpose.
          input: Stream.fromIterable([
            frame(10).sublist(0, 100),
            [...frame(10).sublist(100), ...frame(200)],
            frame(90),
          ]),
        );
        expect(code, 0, reason: log);
        final probe = _probe(out('raw.mov'));
        expect(probe['video']!['width'], 16);
        expect(_duration(probe['format']!), closeTo(2, .05));
      });
    });
  }

  group('cli refuses', () {
    test('no source, or two', () async {
      expect((await run(['-o', out('x.mp4')])).$1, exitUsage);
      expect(
        (await run(['--raw', '--images', 'x', '-o', out('x.mp4')])).$1,
        exitUsage,
      );
    });

    test('--raw without --size, and a bad --size', () async {
      expect((await run(['--raw', '-o', out('x.mp4')])).$1, exitUsage);
      expect(
        (await run(['--raw', '--size', '10', '-o', out('x.mp4')])).$1,
        exitUsage,
      );
    });

    test('a broken manifest', () async {
      File(out('bad.json')).writeAsStringSync('[{"file": "a.png"}]');
      final (code, log) = await run([
        '--manifest',
        out('bad.json'),
        '-o',
        out('x.mp4'),
      ]);
      expect(code, exitUsage);
      expect(log, contains('duration'));
    });

    test('a partial raw frame deletes the file', () async {
      final (code, _) = await run([
        '--raw',
        '--size',
        '4x4',
        '-o',
        out('cut.mp4'),
      ], input: Stream.value(Uint8List(4 * 4 * 4 + 10)));
      expect(code, exitUsage);
      expect(File(out('cut.mp4')).existsSync(), isFalse);
    });

    test('--duration at or before the last raw frame', () async {
      final (code, log) = await run([
        '--raw',
        '--size',
        '4x4',
        '--fps',
        '2',
        '--duration',
        '0.5',
        '-o',
        out('short.mp4'),
      ], input: Stream.value(Uint8List(4 * 4 * 4 * 2)));
      expect(code, exitUsage, reason: log);
      expect(log, contains('--duration must be after the last frame'));
      expect(File(out('short.mp4')).existsSync(), isFalse);
    });

    test('--help', () async {
      final (code, log) = await run(['--help']);
      expect(code, 0);
      expect(log, contains('--manifest'));
    });
  });
}
