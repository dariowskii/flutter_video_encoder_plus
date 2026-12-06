@TestOn('mac-os')
library;

import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

// Audio tracks: PCM to AAC, and the track of a file, checked with ffprobe
// (streams, durations) and a full decode with ffmpeg (Homebrew).
const _ffprobe = '/opt/homebrew/bin/ffprobe';
const _ffmpeg = '/opt/homebrew/bin/ffmpeg';

final bool _tools = File(_ffprobe).existsSync() && File(_ffmpeg).existsSync();

const _width = 320;
const _height = 240;
const _rate = 44100;

Uint8List _gray(int level) =>
    Uint8List(_width * _height * 4)..fillRange(0, _width * _height * 4, level);

/// [seconds] of a 440 Hz stereo sine, interleaved.
Int16List _sine(double seconds) {
  final frames = (seconds * _rate).round();
  final samples = Int16List(frames * 2);
  for (var i = 0; i < frames; i++) {
    final v = (sin(2 * pi * 440 * i / _rate) * 12000).round();
    samples
      ..[i * 2] = v
      ..[i * 2 + 1] = v;
  }
  return samples;
}

/// codec_type → {codec_name, duration} of each stream, and the file's
/// duration under 'format'.
Map<String, Map<String, Object?>> _streams(String path) {
  final result = Process.runSync(_ffprobe, [
    '-v',
    'error',
    '-show_entries',
    'stream=codec_type,codec_name,duration,channels:format=duration',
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

double _seconds(Map<String, Object?> entry) =>
    double.parse(entry['duration']! as String);

/// Decodes every stream; returns ffmpeg's error output (empty when clean).
String _decodeErrors(String path) {
  final result = Process.runSync(_ffmpeg, [
    '-v',
    'error',
    '-i',
    path,
    '-f',
    'null',
    '-',
  ]);
  return '${result.stderr}'.trim();
}

/// Mean volume of the audio, in dB (silence is about -91).
double _meanVolume(String path) {
  final result = Process.runSync(_ffmpeg, [
    '-i',
    path,
    '-map',
    '0:a',
    '-af',
    'volumedetect',
    '-f',
    'null',
    '-',
  ]);
  final match = RegExp(r'mean_volume: (-?[\d.]+) dB')
      .firstMatch('${result.stderr}');
  return double.parse(match!.group(1)!);
}

/// Writes 2 s of video: a frame per second, held to the end.
Future<void> _video(VideoEncoder encoder) async {
  await encoder.addFrame(_gray(40), at: Duration.zero);
  await encoder.addFrame(_gray(200), at: const Duration(seconds: 1));
}

void main() {
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('vep_audio'));
  tearDown(() => folder.deleteSync(recursive: true));
  String out(String name) => '${folder.path}/$name';

  // Every case on each backend; ffmpeg's is forced here, on macOS.
  for (final backend in [EncoderBackend.native, EncoderBackend.ffmpeg]) {
    group(
      'audio ${backend.name}',
      skip: _tools ? false : 'ffmpeg not installed',
      () {
        test('PCM becomes an AAC track as long as the video', () async {
          final path = out('pcm.mp4');
          final encoder = await VideoEncoder.open(
            backend: backend,
            path: path,
            config: const EncoderConfig(
              width: _width,
              height: _height,
              audio: AudioConfig(),
            ),
          );
          // Audio in chunks, interleaved with the video.
          final sine = _sine(2);
          await encoder.addAudio(sine.sublist(0, sine.length ~/ 2));
          await _video(encoder);
          await encoder.addAudio(sine.sublist(sine.length ~/ 2));
          await encoder.finish(end: const Duration(seconds: 2));
          final streams = _streams(path);
          expect(streams['audio']?['codec_name'], 'aac');
          expect(streams['audio']?['channels'], 2);
          expect(_seconds(streams['audio']!), closeTo(2, .05));
          expect(_seconds(streams['format']!), closeTo(2, .05));
          expect(_decodeErrors(path), isEmpty);
          // The sine is there: about -11 dB, far from silence.
          expect(_meanVolume(path), greaterThan(-20));
        });

        test('audio past the end of the video is dropped', () async {
          final path = out('long.mp4');
          final encoder = await VideoEncoder.open(
            backend: backend,
            path: path,
            config: const EncoderConfig(
              width: _width,
              height: _height,
              audio: AudioConfig(),
            ),
          );
          await encoder.addAudio(_sine(5));
          await _video(encoder);
          await encoder.finish(end: const Duration(seconds: 2));
          final streams = _streams(path);
          expect(_seconds(streams['audio']!), lessThan(2.1));
          expect(_seconds(streams['format']!), closeTo(2, .05));
        });

        test('shorter audio leaves the video its length', () async {
          final path = out('short.mp4');
          final encoder = await VideoEncoder.open(
            backend: backend,
            path: path,
            config: const EncoderConfig(
              width: _width,
              height: _height,
              audio: AudioConfig(channels: 1),
            ),
          );
          final mono = Int16List(_rate ~/ 2); // 0.5 s of silence
          await encoder.addAudio(mono);
          await _video(encoder);
          await encoder.finish(end: const Duration(seconds: 2));
          final streams = _streams(path);
          expect(streams['audio']?['channels'], 1);
          expect(_seconds(streams['audio']!), closeTo(.5, .05));
          expect(_seconds(streams['video']!), closeTo(2, .05));
          expect(_meanVolume(path), lessThan(-80));
        });

        test(
          'an audio track never fed is silence as long as the video',
          () async {
            final path = out('silent.mp4');
            final encoder = await VideoEncoder.open(
              backend: backend,
              path: path,
              config: const EncoderConfig(
                width: _width,
                height: _height,
                audio: AudioConfig(),
              ),
            );
            await _video(encoder);
            await encoder.finish(end: const Duration(seconds: 2));
            final streams = _streams(path);
            expect(streams['audio']?['codec_name'], 'aac');
            expect(_seconds(streams['audio']!), closeTo(2, .05));
            expect(_decodeErrors(path), isEmpty);
            expect(_meanVolume(path), lessThan(-80));
          },
        );

        for (final (name, codec) in [('m4a', 'aac'), ('wav', 'pcm_s16le')]) {
          test('the track of a .$name file ($codec) is added as AAC', () async {
            final source = out('source.$name');
            final made = Process.runSync(_ffmpeg, [
              '-v',
              'error',
              '-f',
              'lavfi',
              '-i',
              'sine=frequency=440:duration=3',
              '-ac',
              '2',
              '-c:a',
              codec,
              source,
            ]);
            expect(made.exitCode, 0, reason: '${made.stderr}');
            final path = out('file_$name.mp4');
            final encoder = await VideoEncoder.open(
              backend: backend,
              path: path,
              config: const EncoderConfig(width: _width, height: _height),
              audioFile: source,
            );
            await _video(encoder);
            await encoder.finish(end: const Duration(seconds: 2));
            final streams = _streams(path);
            expect(streams['audio']?['codec_name'], 'aac');
            expect(_seconds(streams['audio']!), closeTo(2, .1));
            expect(_seconds(streams['format']!), closeTo(2, .1));
            expect(_decodeErrors(path), isEmpty);
            expect(_meanVolume(path), greaterThan(-30));
          });
        }

        test('a missing audio file is an io error', () async {
          await expectLater(
            VideoEncoder.open(
              backend: backend,
              path: out('missing.mp4'),
              config: const EncoderConfig(width: _width, height: _height),
              audioFile: out('nope.m4a'),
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

        test('addAudio without an audio track is refused', () async {
          final encoder = await VideoEncoder.open(
            backend: backend,
            path: out('no_audio.mp4'),
            config: const EncoderConfig(width: _width, height: _height),
          );
          addTearDown(encoder.cancel);
          await expectLater(
            encoder.addAudio(Int16List(4)),
            throwsA(isA<VideoEncoderException>()),
          );
        });
      },
    );
  }
}
