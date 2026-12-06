@TestOn('mac-os')
library;

import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/benchmark.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

void main() {
  test('loads the native library built by the hook', () {
    expect(NativeProbe.available, isTrue);
    expect(NativeProbe.abiVersion, 4);
    expect(NativeProbe.backend, 'apple');
  });

  test(
    'creates a H.264 session on macOS',
    () => expect(NativeProbe.h264Available(1080, 1920), isTrue),
  );

  test('refuses sizes outside the limits', () {
    expect(NativeProbe.h264Available(0, 1920), isFalse);
    expect(NativeProbe.h264Available(1080, -2), isFalse);
    expect(
      NativeProbe.h264Available(EncoderConfig.maxDimension + 2, 16),
      isFalse,
    );
  });

  test('copies a frame converting RGBA to BGRA', () {
    final buffer = NativeFrameBuffer(2, 1);
    addTearDown(buffer.free);
    final rgba = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
    buffer.copyAsBgra(rgba);
    expect([for (var i = 0; i < 8; i++) buffer[i]], [3, 2, 1, 4, 7, 6, 5, 8]);
    buffer.copy(rgba);
    expect([for (var i = 0; i < 8; i++) buffer[i]], rgba);
  });

  test('rejects a frame of the wrong size', () {
    final buffer = NativeFrameBuffer(2, 2);
    addTearDown(buffer.free);
    expect(() => buffer.copy(Uint8List(4)), throwsArgumentError);
  });
}
