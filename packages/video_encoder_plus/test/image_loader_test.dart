@TestOn('mac-os')
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/src/image_loader.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

// The command-line tool's image decoding, through ImageIO (native) and
// through ffmpeg: both must give the same pictures.
const _ffmpeg = '/opt/homebrew/bin/ffmpeg';

final bool _tools = File(_ffmpeg).existsSync();

const _halvesGraph =
    'color=red:s=20x20,format=rgba[l];color=blue:s=20x20,format=rgba[r];'
    '[l][r]hstack';

/// Writes [path]: a 40x20 picture, left half red, right half blue.
void _halves(String path, {List<String> extra = const []}) {
  final result = Process.runSync(_ffmpeg, [
    '-v',
    'error',
    '-y',
    '-f',
    'lavfi',
    '-i',
    _halvesGraph,
    '-frames:v',
    '1',
    ...extra,
    path,
  ]);
  expect(result.exitCode, 0, reason: '${result.stderr}');
}

/// [jpeg] with an EXIF APP1 segment saying "rotate 90° clockwise to
/// show" (orientation 6), right after the start-of-image marker.
Uint8List _withOrientation6(Uint8List jpeg) {
  final tiff = [
    ...'MM'.codeUnits, 0, 42, 0, 0, 0, 8, // big-endian, IFD at 8
    0, 1, // one entry
    0x01, 0x12, 0, 3, 0, 0, 0, 1, 0, 6, 0, 0, // Orientation = 6
    0, 0, 0, 0, // no next IFD
  ];
  final payload = [...'Exif'.codeUnits, 0, 0, ...tiff];
  final length = payload.length + 2;
  return Uint8List.fromList([
    ...jpeg.sublist(0, 2),
    0xFF,
    0xE1,
    length >> 8,
    length & 0xFF,
    ...payload,
    ...jpeg.sublist(2),
  ]);
}

List<int> _pixel(DecodedImage image, int x, int y) {
  final i = (y * image.width + x) * 4;
  return image.rgba.sublist(i, i + 4);
}

Matcher _near(List<int> rgba) => predicate<List<int>>(
  (actual) =>
      [for (var i = 0; i < 4; i++) (actual[i] - rgba[i]).abs() <= 6]
          .every((ok) => ok),
  'within 6 of $rgba',
);

void main() {
  late Directory folder;
  setUp(() => folder = Directory.systemTemp.createTempSync('vep_image'));
  tearDown(() => folder.deleteSync(recursive: true));
  String out(String name) => '${folder.path}/$name';

  for (final backend in [EncoderBackend.native, EncoderBackend.ffmpeg]) {
    group(
      'ImageLoader ${backend.name}',
      skip: _tools ? false : 'ffmpeg not installed',
      () {
        test('keeps the size, row 0 at the top', () async {
          _halves(out('h.png'));
          final image = await ImageLoader.load(out('h.png'), backend: backend);
          expect((image.width, image.height), (40, 20));
          expect(_pixel(image, 5, 10), _near([255, 0, 0, 255]));
          expect(_pixel(image, 35, 10), _near([0, 0, 255, 255]));
        });

        test('covers a size: scaled, centred, cropped', () async {
          _halves(out('h.png'));
          final image = await ImageLoader.load(
            out('h.png'),
            width: 20,
            height: 20,
            backend: backend,
          );
          expect((image.width, image.height), (20, 20));
          expect(_pixel(image, 2, 10), _near([255, 0, 0, 255]));
          expect(_pixel(image, 17, 10), _near([0, 0, 255, 255]));
        });

        test('applies the EXIF orientation', () async {
          _halves(out('h.jpg'), extra: ['-q:v', '2']);
          File(out('r.jpg')).writeAsBytesSync(
            _withOrientation6(File(out('h.jpg')).readAsBytesSync()),
          );
          final image = await ImageLoader.load(out('r.jpg'), backend: backend);
          // Turned a quarter clockwise: the left half is now on top.
          expect((image.width, image.height), (20, 40));
          expect(_pixel(image, 10, 5), _near([255, 0, 0, 255]));
          expect(_pixel(image, 10, 35), _near([0, 0, 255, 255]));
        });

        test('gives premultiplied RGBA', () async {
          final made = Process.runSync(_ffmpeg, [
            '-v',
            'error',
            '-y',
            '-f',
            'lavfi',
            '-i',
            'color=0xFF000080:s=4x4,format=rgba',
            '-frames:v',
            '1',
            out('half.png'),
          ]);
          expect(made.exitCode, 0, reason: '${made.stderr}');
          final image = await ImageLoader.load(
            out('half.png'),
            backend: backend,
          );
          expect(_pixel(image, 1, 1), _near([128, 0, 0, 128]));
        });

        test('a missing file is io, a text file is argument', () async {
          await expectLater(
            ImageLoader.load(out('nope.png'), backend: backend),
            throwsA(
              isA<VideoEncoderException>().having(
                (e) => e.code,
                'code',
                VideoEncoderErrorCode.io,
              ),
            ),
          );
          File(out('text.png')).writeAsStringSync('not a picture');
          await expectLater(
            ImageLoader.load(out('text.png'), backend: backend),
            throwsA(
              isA<VideoEncoderException>().having(
                (e) => e.code,
                'code',
                VideoEncoderErrorCode.argument,
              ),
            ),
          );
        });
      },
    );
  }
}
