@TestOn('mac-os')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/src/native/native_encoder.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

// Failure paths and edge cases found in review: failures in the middle
// of a stream, cancel racing finish, awkward paths, frame timing.
const _ffprobe = '/opt/homebrew/bin/ffprobe';
const _ffmpeg = '/opt/homebrew/bin/ffmpeg';

final bool _tools = File(_ffprobe).existsSync() && File(_ffmpeg).existsSync();

const _width = 64;
const _height = 48;
const _config = EncoderConfig(width: _width, height: _height);

Uint8List _frame(int value) =>
    Uint8List(_width * _height * 4)..fillRange(0, _width * _height * 4, value);

TypeMatcher<VideoEncoderException> _code(VideoEncoderErrorCode code) =>
    isA<VideoEncoderException>().having((e) => e.code, 'code', code);

String _probe(String path, String entries) {
  final result = Process.runSync(_ffprobe, [
    '-v',
    'error',
    '-select_streams',
    'v:0',
    '-show_entries',
    entries,
    '-of',
    'csv=p=0',
    path,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
  return (result.stdout as String).trim();
}

void main() {
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('vep_robust'));
  tearDown(() => folder.deleteSync(recursive: true));
  String out(String name) => '${folder.path}/$name';

  group('native failure in the middle of a stream', () {
    test(
      'surfaces the real code and message, then keeps throwing it',
      () async {
        final path = out('fail.mp4');
        final encoder = NativeVideoEncoder.open(
          path: path,
          config: _config,
          audioFile: null,
          slots: 1,
          testFailFrame: 2,
        );
        Object? first;
        try {
          for (var i = 0; i < 30; i++) {
            await encoder.addFrame(
              _frame(i * 8),
              at: Duration(milliseconds: i * 33),
            );
          }
          await encoder.finish();
        } on VideoEncoderException catch (error) {
          first = error;
        }
        expect(first, _code(.encoder));
        expect('$first', contains('test_fail_frame'));
        // Every later call throws the same failure, not a generic one.
        await expectLater(
          encoder.addFrame(_frame(0), at: const Duration(seconds: 5)),
          throwsA(same(first)),
        );
        await expectLater(encoder.finish(), throwsA(same(first)));
        await encoder.cancel(); // no error: the encoder is already closed
        expect(File(path).existsSync(), isFalse);
      },
    );
  });

  for (final backend in [EncoderBackend.native, EncoderBackend.ffmpeg]) {
    group(
      '${backend.name}:',
      skip: _tools ? false : 'ffmpeg not installed',
      () {
        Future<VideoEncoder> open(
          String path, {
          EncoderConfig config = _config,
          String? audioFile,
        }) => VideoEncoder.open(
          path: path,
          config: config,
          audioFile: audioFile,
          backend: backend,
        );

        test('cancel while finishing: finish fails with state or the file '
            'is complete, never both', () async {
          for (var round = 0; round < 10; round++) {
            final path = out('race_$round.mp4');
            final encoder = await open(path);
            for (var i = 0; i < 5; i++) {
              await encoder.addFrame(
                _frame(i * 40),
                at: Duration(milliseconds: i * 100),
              );
            }
            final finishing = encoder.finish();
            final cancelling = encoder.cancel();
            String? done;
            Object? error;
            try {
              done = await finishing;
            } on VideoEncoderException catch (e) {
              error = e;
            }
            await cancelling;
            if (done != null) {
              expect(File(path).existsSync(), isTrue, reason: 'round $round');
            } else {
              expect(error, _code(.state), reason: 'round $round');
              expect(File(path).existsSync(), isFalse, reason: 'round $round');
            }
          }
        });

        test('HEVC with the default profile is Main', () async {
          final path = out('hevc_default.mp4');
          final encoder = await open(
            path,
            config: _config.copyWith(codec: .hevc),
          );
          await encoder.addFrame(_frame(90), at: Duration.zero);
          await encoder.finish(end: const Duration(seconds: 1));
          expect(_probe(path, 'stream=codec_name,profile'), 'hevc,Main');
        });

        test('writes to paths with a leading dash, colons, spaces and '
            'non-ASCII letters', () async {
          final audio = out('-a: tône.m4a');
          final made = Process.runSync(_ffmpeg, [
            '-v',
            'error',
            '-f',
            'lavfi',
            '-i',
            'sine=frequency=440:duration=1',
            'file:$audio',
          ]);
          expect(made.exitCode, 0, reason: '${made.stderr}');
          final path = out('-v: città ñ.mp4');
          final encoder = await open(path, audioFile: audio);
          await encoder.addFrame(_frame(200), at: Duration.zero);
          await encoder.finish(end: const Duration(seconds: 1));
          expect(_probe('file:$path', 'stream=codec_name'), 'h264');
        });

        test('the first frame is shown from zero', () async {
          final path = out('late_start.mp4');
          final encoder = await open(path);
          await encoder.addFrame(_frame(255), at: const Duration(seconds: 2));
          await encoder.addFrame(_frame(0), at: const Duration(seconds: 3));
          await encoder.finish(end: const Duration(seconds: 4));
          final times = _probe(path, 'packet=pts_time').split('\n');
          expect(double.parse(times.first), closeTo(0, 1e-6));
        });

        test('refuses frames closer than one timescale tick', () async {
          final encoder = await open(out('ticks.mp4'));
          addTearDown(encoder.cancel);
          await encoder.addFrame(_frame(1), at: Duration.zero);
          await expectLater(
            encoder.addFrame(_frame(2), at: const Duration(microseconds: 5)),
            throwsA(
              _code(.argument)
                  .having((e) => e.message, 'message', contains('closer')),
            ),
          );
        });

        test('a low frame rate gives the right length', () async {
          final path = out('low_rate.mp4');
          final encoder = await open(
            path,
            config: _config.copyWith(frameRate: 1),
          );
          for (var i = 0; i < 3; i++) {
            await encoder.addFrame(_frame(i * 60), at: Duration(seconds: i));
          }
          await encoder.finish();
          expect(
            double.parse(_probe(path, 'format=duration')),
            closeTo(3, .05),
          );
        });

        test('audio may run at most maxAudioLead past the frames', () async {
          const rate = 8000;
          final encoder = await open(
            out('lead.mp4'),
            config: _config.copyWith(
              audio: const AudioConfig(sampleRate: rate, channels: 1),
            ),
          );
          addTearDown(encoder.cancel);
          final lead = VideoEncoder.maxAudioLead.inSeconds;
          // Up to the limit before any frame.
          await encoder.addAudio(Int16List(rate * lead));
          await expectLater(
            encoder.addAudio(Int16List(1)),
            throwsA(
              _code(.argument).having(
                (e) => e.message,
                'message',
                contains('add frames first'),
              ),
            ),
          );
          // A frame at 3 s moves the limit by 3 s.
          await encoder.addFrame(_frame(1), at: Duration.zero);
          await encoder.addFrame(_frame(2), at: const Duration(seconds: 3));
          await encoder.addAudio(Int16List(rate * 3));
          await expectLater(
            encoder.addAudio(Int16List(1)),
            throwsA(_code(.argument)),
          );
        });

        test('a refused open keeps the file already there', () async {
          final path = out('keep.mp4');
          File(path).writeAsStringSync('previous');
          await expectLater(
            open(path, audioFile: out('missing.m4a')),
            throwsA(_code(.io)),
          );
          expect(File(path).readAsStringSync(), 'previous');
        });

        test('a refused open says why', () async {
          await expectLater(
            open(out('why.mp4'), audioFile: out('missing.m4a')),
            throwsA(
              isA<VideoEncoderException>().having(
                (e) => e.message,
                'message',
                allOf(isNot(endsWith('refused')), isNotEmpty),
              ),
            ),
          );
        });
      },
    );
  }
}
