@TestOn('mac-os')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

// End-to-end tests of the Apple encoder: each writes a real file and
// checks it with ffprobe / ffmpeg (Homebrew), skipped when missing.
const _ffprobe = '/opt/homebrew/bin/ffprobe';
const _ffmpeg = '/opt/homebrew/bin/ffmpeg';

final bool _tools = File(_ffprobe).existsSync() && File(_ffmpeg).existsSync();

const _width = 320;
const _height = 240;

Uint8List _solid(int r, int g, int b) {
  final bytes = Uint8List(_width * _height * 4);
  for (var i = 0; i < bytes.length; i += 4) {
    bytes
      ..[i] = r
      ..[i + 1] = g
      ..[i + 2] = b
      ..[i + 3] = 255;
  }
  return bytes;
}

const _probeEntries =
    'stream=codec_name,profile,width,height,color_space,color_transfer,'
    'color_primaries,nb_read_packets,avg_frame_rate'
    ':format=duration:format_tags=major_brand';

Map<String, Object?> _probe(String path) {
  final result = Process.runSync(_ffprobe, [
    '-v',
    'error',
    '-select_streams',
    'v:0',
    '-count_packets',
    '-show_entries',
    _probeEntries,
    '-of',
    'json',
    path,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  final json = jsonDecode(result.stdout as String) as Map<String, Object?>;
  final stream = (json['streams']! as List).first as Map<String, Object?>;
  final format = json['format']! as Map<String, Object?>;
  return {
    ...stream,
    'duration': double.parse(format['duration']! as String),
    'brand': (format['tags'] as Map?)?['major_brand'],
  };
}

List<double> _packetTimes(String path) {
  final result = Process.runSync(_ffprobe, [
    '-v',
    'error',
    '-select_streams',
    'v:0',
    '-show_entries',
    'packet=pts_time',
    '-of',
    'csv=p=0',
    path,
  ]);
  return [
    for (final line in (result.stdout as String).split('\n'))
      if (line.trim().isNotEmpty) double.parse(line.trim()),
  ]..sort();
}

/// RGB of the centre pixel of the frame shown at [seconds]: decodes
/// every frame as is (frames may be far apart) and picks the last one
/// that starts at or before [seconds].
List<int> _pixelAt(String path, double seconds) {
  final times = Process.runSync(_ffprobe, [
    '-v',
    'error',
    '-select_streams',
    'v:0',
    '-show_entries',
    'frame=best_effort_timestamp_time',
    '-of',
    'csv=p=0',
    path,
  ]);
  final starts = [
    for (final line in (times.stdout as String).split('\n'))
      if (line.trim().isNotEmpty) double.parse(line.trim().split(',').first),
  ];
  final decoded = Process.runSync(_ffmpeg, [
    '-v',
    'error',
    '-i',
    path,
    '-fps_mode',
    'passthrough',
    '-f',
    'rawvideo',
    '-pix_fmt',
    'rgb24',
    '-',
  ], stdoutEncoding: null);
  final bytes = decoded.stdout as List<int>;
  const frameBytes = _width * _height * 3;
  expect(bytes.length, starts.length * frameBytes);
  final index = starts.lastIndexWhere((start) => start <= seconds + 1e-6);
  expect(index, isNonNegative, reason: 'no frame shown at $seconds s');
  final centre =
      index * frameBytes + ((_height ~/ 2) * _width + _width ~/ 2) * 3;
  return bytes.sublist(centre, centre + 3);
}

Matcher _closeTo(List<int> rgb) => predicate<List<int>>(
  (actual) =>
      [for (var i = 0; i < 3; i++) (actual[i] - rgb[i]).abs() <= 12]
          .every((ok) => ok),
  'within 12 of $rgb',
);

void main() {
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('vep_test'));
  tearDown(() => folder.deleteSync(recursive: true));

  String out(String name) => '${folder.path}/$name';

  const config = EncoderConfig(width: _width, height: _height);

  // Every case on each backend; ffmpeg's is forced here, on macOS.
  for (final backend in [EncoderBackend.native, EncoderBackend.ffmpeg]) {
    group(
      'VideoEncoder ${backend.name}',
      skip: _tools ? false : 'ffmpeg not installed',
      () {
        test('150 frames at 30 fps make an exact 5 s H.264 MP4', () async {
          final path = out('grid.mp4');
          final encoder = await VideoEncoder.open(
            path: path,
            config: config,
            backend: backend,
          );
          for (var i = 0; i < 150; i++) {
            final frame = _solid(i, 255 - i, 128);
            await encoder.addFrame(
              frame,
              at: Duration(microseconds: i * 1000000 ~/ 30),
            );
          }
          expect(await encoder.finish(), path);
          final info = _probe(path);
          expect(info['codec_name'], 'h264');
          expect(info['profile'], 'High');
          expect(info['width'], _width);
          expect(info['height'], _height);
          expect(info['nb_read_packets'], '150');
          expect(info['avg_frame_rate'], '30/1');
          expect(info['duration'], closeTo(5, .01));
          expect(info['color_primaries'], 'bt709');
          expect(info['color_transfer'], 'bt709');
          expect(info['color_space'], 'bt709');
          expect(info['brand'], isNot('qt  '));
        });

        test(
          'keeps colours: red, green, blue survive the round trip',
          () async {
            final path = out('colours.mp4');
            final encoder = await VideoEncoder.open(
              path: path,
              config: config,
              backend: backend,
            );
            await encoder.addFrame(_solid(255, 0, 0), at: Duration.zero);
            await encoder.addFrame(
              _solid(0, 255, 0),
              at: const Duration(seconds: 1),
            );
            await encoder.addFrame(
              _solid(0, 0, 255),
              at: const Duration(seconds: 2),
            );
            await encoder.finish(end: const Duration(seconds: 3));
            expect(_pixelAt(path, .5), _closeTo([255, 0, 0]));
            expect(_pixelAt(path, 1.5), _closeTo([0, 255, 0]));
            expect(_pixelAt(path, 2.5), _closeTo([0, 0, 255]));
          },
        );

        test('holds frames: 3 frames over 5 s, last one held', () async {
          final path = out('holds.mp4');
          final encoder = await VideoEncoder.open(
            path: path,
            config: config,
            backend: backend,
          );
          for (var s = 0; s < 3; s++) {
            await encoder.addFrame(
              _solid(80 * s, 0, 0),
              at: Duration(seconds: s),
            );
          }
          await encoder.finish(end: const Duration(seconds: 5));
          // Native: the last frame is repeated halfway to the end (see
          // vep_apple.m). ffmpeg: the last frame carries its length.
          expect(
            _packetTimes(path),
            backend == .native ? [0, 1, 2, 3.5] : [0, 1, 2],
          );
          expect(_probe(path)['duration'], closeTo(5, .05));
          expect(_pixelAt(path, 4.5), _closeTo([160, 0, 0]));
        });

        test('without an end time the last frame lasts one frame', () async {
          final path = out('no_end.mp4');
          final encoder = await VideoEncoder.open(
            path: path,
            config: config,
            backend: backend,
          );
          await encoder.addFrame(_solid(0, 0, 0), at: Duration.zero);
          await encoder.addFrame(
            _solid(9, 9, 9),
            at: const Duration(seconds: 1),
          );
          await encoder.finish();
          expect(_probe(path)['duration'], closeTo(1 + 1 / 30, .01));
        });

        test('one slot: every frame arrives, in order', () async {
          final path = out('one_slot.mp4');
          final encoder = await VideoEncoder.open(
            backend: backend,
            path: path,
            config: config,
            slots: 1,
          );
          for (var i = 0; i < 60; i++) {
            await encoder.addFrame(
              _solid(i * 4, 0, 0),
              at: Duration(microseconds: i * 1000000 ~/ 30),
            );
          }
          await encoder.finish();
          expect(_probe(path)['nb_read_packets'], '60');
          expect(_pixelAt(path, 0), _closeTo([0, 0, 0]));
          expect(_pixelAt(path, 59 / 30), _closeTo([236, 0, 0]));
        });

        test('cancel deletes the file and ends the encoder', () async {
          final path = out('cancelled.mp4');
          final encoder = await VideoEncoder.open(
            path: path,
            config: config,
            backend: backend,
          );
          await encoder.addFrame(_solid(1, 2, 3), at: Duration.zero);
          await encoder.cancel();
          expect(File(path).existsSync(), isFalse);
          await encoder.cancel(); // no-op
          await expectLater(
            encoder.addFrame(_solid(1, 2, 3), at: const Duration(seconds: 1)),
            throwsA(isA<VideoEncoderException>()),
          );
          await expectLater(
            encoder.finish(),
            throwsA(
              isA<VideoEncoderException>().having(
                (e) => e.code,
                'code',
                VideoEncoderErrorCode.state,
              ),
            ),
          );
        });

        test('HEVC in a QuickTime file, BT.601 tags', () async {
          final path = out('hevc.mov');
          final encoder = await VideoEncoder.open(
            backend: backend,
            path: path,
            config: const EncoderConfig(
              width: _width,
              height: _height,
              codec: .hevc,
              profile: .main,
              color: .bt601,
              container: .mov,
            ),
          );
          await encoder.addFrame(_solid(0, 255, 0), at: Duration.zero);
          await encoder.finish(end: const Duration(seconds: 1));
          final info = _probe(path);
          expect(info['codec_name'], 'hevc');
          expect(info['brand'], 'qt  ');
          expect(info['color_space'], 'smpte170m');
          expect(_pixelAt(path, .5), _closeTo([0, 255, 0]));
        });

        test(
          'HEVC with alpha keeps transparency (premultiplied in)',
          skip: backend == .ffmpeg ? 'alpha is native only' : false,
          () async {
            final path = out('alpha.mov');
            final encoder = await VideoEncoder.open(
              backend: backend,
              path: path,
              config: const EncoderConfig(
                width: _width,
                height: _height,
                codec: .hevc,
                profile: .main,
                container: .mov,
                alpha: true,
              ),
            );
            expect(encoder.outputSize, (width: _width, height: _height));
            // Left half opaque red; right half red at 50% alpha, premultiplied.
            final frame = Uint8List(_width * _height * 4);
            for (var y = 0; y < _height; y++) {
              for (var x = 0; x < _width; x++) {
                final i = (y * _width + x) * 4;
                final half = x >= _width ~/ 2;
                frame
                  ..[i] = half ? 128 : 255
                  ..[i + 3] = half ? 128 : 255;
              }
            }
            await encoder.addFrame(frame, at: Duration.zero);
            await encoder.finish(end: const Duration(seconds: 1));
            List<int> bgra(int x, int y) {
              final result = Process.runSync('xcrun', [
                'swift',
                'test/tool/pixel_at.swift',
                path,
                '$x',
                '$y',
              ]);
              expect(result.exitCode, 0, reason: '${result.stderr}');
              return [
                for (final v in (result.stdout as String).trim().split(' '))
                  int.parse(v),
              ];
            }

            final opaque = bgra(_width ~/ 4, _height ~/ 2);
            final translucent = bgra(_width * 3 ~/ 4, _height ~/ 2);
            expect(opaque[3], greaterThan(245));
            expect(translucent[3], inInclusiveRange(118, 138));
          },
          timeout: const Timeout(Duration(minutes: 2)),
        );

        test('finishing without frames fails and leaves no file', () async {
          final path = out('empty.mp4');
          final encoder = await VideoEncoder.open(
            path: path,
            config: config,
            backend: backend,
          );
          await expectLater(
            encoder.finish(),
            throwsA(
              isA<VideoEncoderException>().having(
                (e) => e.code,
                'code',
                VideoEncoderErrorCode.argument,
              ),
            ),
          );
          expect(File(path).existsSync(), isFalse);
        });
      },
    );

    group('VideoEncoder ${backend.name} refuses', () {
      test('odd sizes', () async {
        await expectLater(
          VideoEncoder.open(
            backend: backend,
            path: out('odd.mp4'),
            config: const EncoderConfig(width: 321, height: 240),
          ),
          throwsA(isA<VideoEncoderException>()),
        );
      });

      test('HEVC with the baseline profile', () async {
        await expectLater(
          VideoEncoder.open(
            backend: backend,
            path: out('hevc_baseline.mp4'),
            config: const EncoderConfig(
              width: _width,
              height: _height,
              codec: .hevc,
              profile: .baseline,
            ),
          ),
          throwsA(
            isA<VideoEncoderException>().having(
              (e) => e.code,
              'code',
              VideoEncoderErrorCode.argument,
            ),
          ),
        );
      });

      test('slots outside 1 to 64', () async {
        for (final slots in [0, 65]) {
          await expectLater(
            VideoEncoder.open(
              backend: backend,
              path: out('slots.mp4'),
              config: config,
              slots: slots,
            ),
            throwsA(
              isA<VideoEncoderException>().having(
                (e) => e.code,
                'code',
                VideoEncoderErrorCode.argument,
              ),
            ),
          );
        }
      });

      test('alpha without HEVC in MOV', () async {
        await expectLater(
          VideoEncoder.open(
            backend: backend,
            path: out('alpha.mp4'),
            config: const EncoderConfig(
              width: _width,
              height: _height,
              alpha: true,
            ),
          ),
          throwsA(isA<VideoEncoderException>()),
        );
      });

      test('audio from a file and from PCM together', () async {
        await expectLater(
          VideoEncoder.open(
            backend: backend,
            path: out('two_audio.mp4'),
            config: const EncoderConfig(
              width: _width,
              height: _height,
              audio: AudioConfig(),
            ),
            audioFile: out('missing.m4a'),
          ),
          throwsA(isA<VideoEncoderException>()),
        );
      });

      test('alpha on the ffmpeg backend', skip: backend == .native, () async {
        await expectLater(
          VideoEncoder.open(
            backend: backend,
            path: out('alpha.mov'),
            config: const EncoderConfig(
              width: _width,
              height: _height,
              codec: .hevc,
              profile: .main,
              container: .mov,
              alpha: true,
            ),
          ),
          throwsA(
            isA<VideoEncoderException>().having(
              (e) => e.code,
              'code',
              VideoEncoderErrorCode.unsupported,
            ),
          ),
        );
      });

      test('a folder that does not exist', () async {
        await expectLater(
          VideoEncoder.open(
            backend: backend,
            path: out('missing/x.mp4'),
            config: config,
          ),
          throwsA(
            isA<VideoEncoderException>().having(
              (e) => e.code,
              'code',
              VideoEncoderErrorCode.io,
            ),
          ),
        );
      });

      test('frames of the wrong size and times that go back', () async {
        final path = out('bad_frames.mp4');
        final encoder = await VideoEncoder.open(
          path: path,
          config: config,
          backend: backend,
        );
        addTearDown(encoder.cancel);
        await expectLater(
          encoder.addFrame(Uint8List(4), at: Duration.zero),
          throwsA(isA<VideoEncoderException>()),
        );
        await encoder.addFrame(_solid(0, 0, 0), at: const Duration(seconds: 1));
        await expectLater(
          encoder.addFrame(_solid(0, 0, 0), at: const Duration(seconds: 1)),
          throwsA(
            isA<VideoEncoderException>().having(
              (e) => e.code,
              'code',
              VideoEncoderErrorCode.argument,
            ),
          ),
        );
      });
    });
  }
}
