import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:video_encoder_plus/src/native/bindings.dart';

/// What the native library built for this target can do. Phase 0
/// probe: proves the build hook compiled and linked the platform's
/// media frameworks.
abstract final class NativeProbe() {
  /// C ABI version the library was built with.
  static int get abiVersion => vep_abi_version();

  /// Native backend compiled in: `apple` or `android`. Other
  /// platforms have no native library (they encode with ffmpeg).
  static String get backend => vep_backend().toDartString();

  /// Whether a H.264 encoder session of [width] × [height] can be
  /// created now; `null` on a backend without encoders.
  static bool? h264Available(int width, int height) =>
      switch (vep_h264_probe(width, height)) {
        < 0 => null,
        0 => false,
        _ => true,
      };
}

/// A native frame buffer that Dart frames are copied into, as the
/// encoder will do with each RGBA frame. Phase 0: measures the handoff.
class NativeFrameBuffer(
  /// Width of a frame, in pixels.
  final int width,

  /// Height of a frame, in pixels.
  final int height,
) {
  /// Allocates a buffer for frames of [width] × [height] RGBA pixels.
  this {
    if (_pointer == nullptr) throw StateError('out of native memory');
  }

  Pointer<Uint8> _pointer = vep_buffer_alloc(width * height * 4);

  int get _size => width * height * 4;

  void _check(Uint8List rgba) {
    if (_pointer == nullptr) throw StateError('buffer freed');
    if (rgba.length != _size) {
      throw ArgumentError.value(rgba.length, 'rgba', 'expected $_size bytes');
    }
  }

  /// Copies [rgba] as is.
  void copy(Uint8List rgba) {
    _check(rgba);
    vep_copy(rgba.address, _pointer, _size);
  }

  /// Copies [rgba] converting it to BGRA, as the Apple encoder needs.
  void copyAsBgra(Uint8List rgba) {
    _check(rgba);
    final error = vep_rgba_to_bgra(
      rgba.address,
      _pointer,
      width,
      height,
      width * 4,
    );
    if (error != 0) throw StateError('swizzle failed: $error');
  }

  /// Byte [index] of the buffer, for tests.
  int operator [](int index) => _pointer[index];

  /// Frees the native memory; the buffer cannot be used after.
  void free() {
    if (_pointer == nullptr) return;
    vep_buffer_free(_pointer);
    _pointer = nullptr;
  }
}
