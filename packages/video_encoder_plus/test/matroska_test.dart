import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/src/ffmpeg/matroska.dart';

void main() {
  group('Matroska.encodeSize', () {
    // All value bits set means "unknown size" in EBML: such values need
    // one byte more.
    const cases = {
      0: [0x80],
      126: [0xFE],
      127: [0x40, 0x7F],
      16382: [0x7F, 0xFE],
      16383: [0x20, 0x3F, 0xFF],
    };
    for (final MapEntry(key: value, value: bytes) in cases.entries) {
      test('$value', () => expect(Matroska.encodeSize(value), bytes));
    }
  });

  test('blockParts joined equal block', () {
    final data = Uint8List.fromList(List.generate(300, (i) => i & 0xFF));
    for (final durationUs in [null, 40000]) {
      final parts = Matroska.blockParts(
        track: Matroska.videoTrack,
        timeUs: 123456,
        data: data,
        durationUs: durationUs,
      );
      expect(identical(parts[1], data), isTrue, reason: 'frame not copied');
      expect(
        [for (final part in parts) ...part],
        Matroska.block(
          track: Matroska.videoTrack,
          timeUs: 123456,
          data: data,
          durationUs: durationUs,
        ),
      );
    }
  });
}
