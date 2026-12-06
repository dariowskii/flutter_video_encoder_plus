@TestOn('mac-os')
library;

import 'dart:convert';
import 'dart:io';

import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';

// Widgets to MP4 on the host: flutter test loads the native library, and
// ffprobe / ffmpeg (Homebrew) check the files.
const _ffprobe = '/opt/homebrew/bin/ffprobe';
const _ffmpeg = '/opt/homebrew/bin/ffmpeg';

final bool _tools = File(_ffprobe).existsSync() && File(_ffmpeg).existsSync();

/// Red for the first second, then green, then blue; top half white.
Widget _scene(Duration t) {
  final color = switch (t.inMilliseconds) {
    < 1000 => const Color(0xFFFF0000),
    < 2000 => const Color(0xFF00FF00),
    _ => const Color(0xFF0000FF),
  };
  return Column(
    children: [
      Expanded(child: Container(color: const Color(0xFFFFFFFF))),
      Expanded(child: Container(color: color)),
    ],
  );
}

Map<String, Object?> _probe(String path) {
  final result = Process.runSync(_ffprobe, [
    '-v',
    'error',
    '-select_streams',
    'v:0',
    '-count_packets',
    '-show_entries',
    'stream=width,height,nb_read_packets:format=duration',
    '-of',
    'json',
    path,
  ]);
  final json = jsonDecode(result.stdout as String) as Map<String, Object?>;
  final stream = (json['streams']! as List).first as Map<String, Object?>;
  final format = json['format']! as Map<String, Object?>;
  return {...stream, 'duration': double.parse(format['duration']! as String)};
}

/// RGB at (x, y) of the frame shown at [seconds].
List<int> _pixel(String path, double seconds, int x, int y) {
  final result = Process.runSync(_ffmpeg, [
    '-v',
    'error',
    '-ss',
    '$seconds',
    '-i',
    path,
    '-vf',
    'crop=2:2:$x:$y,scale=1:1',
    '-frames:v',
    '1',
    '-f',
    'rawvideo',
    '-pix_fmt',
    'rgb24',
    '-',
  ], stdoutEncoding: null);
  return result.stdout as List<int>;
}

Matcher _near(List<int> rgb) => predicate<List<int>>(
  (actual) =>
      [for (var i = 0; i < 3; i++) (actual[i] - rgb[i]).abs() <= 16]
          .every((ok) => ok),
  'within 16 of $rgb',
);

void main() {
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('wv_test'));
  tearDown(() => folder.deleteSync(recursive: true));

  group('WidgetVideo.render', skip: _tools ? false : 'ffmpeg missing', () {
    testWidgets('makes a video of a widget over time', (tester) async {
      final path = '${folder.path}/scene.mp4';
      final progress = <double>[];
      await tester.runAsync(
        () => WidgetVideo.render(
          path: path,
          size: const Size(160, 120),
          pixelRatio: 2,
          duration: const Duration(seconds: 3),
          fps: 10,
          builder: _scene,
          onProgress: progress.add,
        ),
      );
      final info = _probe(path);
      expect(info['width'], 320);
      expect(info['height'], 240);
      expect(info['nb_read_packets'], '30');
      expect(info['duration'], closeTo(3, .01));
      expect(progress.last, 1);
      expect(_pixel(path, .5, 160, 40), _near([255, 255, 255]));
      expect(_pixel(path, .5, 160, 200), _near([255, 0, 0]));
      expect(_pixel(path, 1.5, 160, 200), _near([0, 255, 0]));
      expect(_pixel(path, 2.5, 160, 200), _near([0, 0, 255]));
    });

    testWidgets('isStatic skips frames and holds the previous one', (
      tester,
    ) async {
      final path = '${folder.path}/static.mp4';
      var built = 0;
      await tester.runAsync(
        () => WidgetVideo.render(
          path: path,
          size: const Size(160, 120),
          duration: const Duration(seconds: 3),
          fps: 10,
          builder: (t) {
            built++;
            return _scene(t);
          },
          // Only the frame where the colour changes is new.
          isStatic: (t) => t.inMilliseconds % 1000 != 0,
        ),
      );
      expect(built, 3);
      final info = _probe(path);
      expect(info['duration'], closeTo(3, .01));
      // Three frames a second apart: the last gap matches, so no repeat.
      expect(info['nb_read_packets'], '3');
      expect(_pixel(path, 2, 80, 100), _near([0, 0, 255]));
    });

    testWidgets('cancelling deletes the file', (tester) async {
      final path = '${folder.path}/cancelled.mp4';
      var frames = 0;
      final error = await tester.runAsync(() async {
        try {
          await WidgetVideo.render(
            path: path,
            size: const Size(160, 120),
            duration: const Duration(seconds: 3),
            fps: 10,
            builder: _scene,
            isCancelled: () => ++frames > 5,
          );
          return null;
        } on WidgetVideoCancelled catch (error) {
          return error;
        }
      });
      expect(error, isA<WidgetVideoCancelled>());
      expect(File(path).existsSync(), isFalse);
    });

    testWidgets('an odd picture size is refused', (tester) async {
      final error = await tester.runAsync(() async {
        try {
          await WidgetVideo.render(
            path: '${folder.path}/odd.mp4',
            size: const Size(161, 120),
            duration: const Duration(seconds: 1),
            builder: _scene,
          );
          return null;
        } on VideoEncoderException catch (error) {
          return error;
        }
      });
      expect(error?.code, VideoEncoderErrorCode.argument);
    });
  });

  group('WidgetVideo.render with', skip: _tools ? false : 'ffmpeg missing', () {
    testWidgets('an audio file: the track is cut at the duration', (
      tester,
    ) async {
      final audio = '${folder.path}/tone.m4a';
      final made = Process.runSync(_ffmpeg, [
        '-v',
        'error',
        '-f',
        'lavfi',
        '-i',
        'sine=frequency=440:duration=5',
        audio,
      ]);
      expect(made.exitCode, 0, reason: '${made.stderr}');
      final path = '${folder.path}/audio.mp4';
      await tester.runAsync(
        () => WidgetVideo.render(
          path: path,
          size: const Size(160, 120),
          duration: const Duration(seconds: 2),
          fps: 10,
          builder: _scene,
          audioFile: audio,
        ),
      );
      final result = Process.runSync(_ffprobe, [
        '-v',
        'error',
        '-select_streams',
        'a:0',
        '-show_entries',
        'stream=codec_name,duration',
        '-of',
        'csv=p=0',
        path,
      ]);
      final [codec, duration] = (result.stdout as String).trim().split(',');
      expect(codec, 'aac');
      expect(double.parse(duration), closeTo(2, .1));
    });

    testWidgets('alpha: what is not painted stays transparent', (tester) async {
      final path = '${folder.path}/alpha.mov';
      await tester.runAsync(
        () => WidgetVideo.render(
          path: path,
          size: const Size(160, 120),
          duration: const Duration(seconds: 1),
          fps: 10,
          config: const EncoderConfig(
            width: 2,
            height: 2,
            codec: .hevc,
            container: .mov,
            alpha: true,
          ),
          // Left half opaque red, right half not painted.
          builder: (_) => Row(
            children: [
              Expanded(child: Container(color: const Color(0xFFFF0000))),
              const Expanded(child: SizedBox.expand()),
            ],
          ),
        ),
      );
      List<int> bgra(int x, int y) {
        final result = Process.runSync('xcrun', [
          'swift',
          '../video_encoder_plus/test/tool/pixel_at.swift',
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

      expect(bgra(40, 60)[3], greaterThan(245));
      expect(bgra(120, 60)[3], lessThan(10));
    }, timeout: const Timeout(Duration(minutes: 2)));
  });

  testWidgets('wrapFrom keeps working after its context is unmounted', (
    tester,
  ) async {
    late Widget Function(Widget) wrap;
    await tester.pumpWidget(
      Directionality(
        textDirection: .rtl,
        child: DefaultTextStyle(
          style: const TextStyle(color: Color(0xFF00FF00)),
          child: Builder(
            builder: (context) {
              wrap = OffscreenRenderer.wrapFrom(context, pixelRatio: 2);
              return const SizedBox();
            },
          ),
        ),
      ),
    );
    await tester.pumpWidget(const SizedBox()); // unmounts the context
    final renderer = OffscreenRenderer(
      size: const Size(4, 4),
      pixelRatio: 2,
      wrap: wrap,
    );
    addTearDown(renderer.dispose);
    // Paints the inherited text colour, on the side the direction starts.
    final image = (await tester.runAsync(
      () => renderer.render(
        Builder(
          builder: (context) => Align(
            alignment: AlignmentDirectional.centerStart,
            child: Container(
              width: 2,
              height: 4,
              color: DefaultTextStyle.of(context).style.color,
            ),
          ),
        ),
      ),
    ))!;
    final width = image.width;
    final bytes = (await tester.runAsync(image.toByteData))!;
    image.dispose();
    int alphaAt(int x) => bytes.getUint8((4 * 8 + x) * 4 + 3);
    int greenAt(int x) => bytes.getUint8((4 * 8 + x) * 4 + 1);
    expect(width, 8);
    expect(alphaAt(1), 0); // left side empty: right to left
    expect(alphaAt(6), 255);
    expect(greenAt(6), 255);
  });

  testWidgets('dispose twice does nothing the second time', (_) async {
    OffscreenRenderer(size: const Size(4, 4))
      ..paint(const SizedBox())
      ..dispose()
      ..dispose();
  });
}
