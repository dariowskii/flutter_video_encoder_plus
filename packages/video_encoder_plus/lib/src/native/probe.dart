import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:video_encoder_plus/src/native/bindings.dart';

/// What the native library built for this target can do: a check that
/// the build hook compiled and linked the platform's media frameworks.
abstract final class NativeProbe() {
  /// Whether this platform has a native library at all (iOS, macOS,
  /// Android). Elsewhere encoding goes through ffmpeg, and the other
  /// members return null.
  static bool get available =>
      Platform.isIOS || Platform.isMacOS || Platform.isAndroid;

  /// C ABI version the library was built with.
  static int? get abiVersion => available ? vep_abi_version() : null;

  /// Native backend compiled in: `apple` or `android`.
  static String? get backend => available ? vep_backend().toDartString() : null;

  /// Whether a H.264 encoder session of [width] × [height] can be
  /// created now (on Android: whether the encoder accepts the size).
  static bool? h264Available(int width, int height) => available
      ? switch (vep_h264_probe(width, height)) {
          < 0 => null,
          0 => false,
          _ => true,
        }
      : null;
}

/// A native frame buffer that Dart frames are copied into, as the
/// encoder does with each RGBA frame: for measuring that handoff.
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
  int operator [](int index) {
    if (_pointer == nullptr) throw StateError('buffer freed');
    RangeError.checkValidIndex(index, this, 'index', _size);
    return _pointer[index];
  }

  /// Frees the native memory; the buffer cannot be used after.
  void free() {
    if (_pointer == nullptr) return;
    vep_buffer_free(_pointer);
    _pointer = nullptr;
  }
}
