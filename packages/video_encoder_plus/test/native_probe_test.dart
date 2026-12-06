import 'dart:io';
import 'dart:typed_data';

import 'package:test/test.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

void main() {
  test('loads the native library built by the hook', () {
    expect(NativeProbe.abiVersion, 1);
    expect(NativeProbe.backend, Platform.isMacOS ? 'apple' : 'generic');
  });

  test(
    'creates a H.264 session on macOS',
    () => expect(NativeProbe.h264Available(1080, 1920), isTrue),
    skip: Platform.isMacOS ? false : 'no native encoder on this host',
  );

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
