import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:video_encoder_plus/src/config.dart';
import 'package:video_encoder_plus/src/native/bindings.dart';

/// Why the encoder refused a call or failed.
enum VideoEncoderError() {
  /// A setting or argument is not valid.
  argument,

  /// This platform's encoder cannot do what was asked.
  unsupported,

  /// The encoder was already finished, cancelled or failed.
  state,

  /// The file could not be created or written.
  io,

  /// The platform encoder failed.
  encoder;

  static VideoEncoderError _of(int code) => switch (code) {
    vepErrorArgument => argument,
    vepErrorUnsupported => unsupported,
    vepErrorState => state,
    vepErrorIo => io,
    _ => encoder,
  };
}

/// Thrown when the encoder refuses a call or fails.
class const VideoEncoderException(
  /// Why.
  final VideoEncoderError error,

  /// Details, possibly from the platform encoder.
  final String message,
) implements Exception {
  /// Creates a [VideoEncoderException].
  this;

  @override
  String toString() => 'VideoEncoderException(${error.name}): $message';
}

/// Encodes RGBA frames into a video file with the platform's hardware
/// encoder.
///
/// Frames carry their own presentation time, so a frame can stay on
/// screen as long as needed without being sent again. [addFrame] copies
/// the frame and returns at once while the encoder has a free slot; when
/// all slots are taken it waits for one, which keeps memory bounded.
///
/// ```dart
/// final encoder = VideoEncoder.open(path: out, config: config);
/// await encoder.addFrame(first, at: Duration.zero);
/// await encoder.addFrame(second, at: const Duration(seconds: 2));
/// await encoder.finish(end: const Duration(seconds: 5));
/// ```
class VideoEncoder._(
  /// File being written.
  final String path,

  /// Settings of the video.
  final EncoderConfig config,
  final Pointer<VepEncoder> _handle,
  final NativeCallable<VepCallback> _callable,
) implements Finalizable {
  /// Wraps an opened native encoder.
  this {
    _finalizer.attach(this, _handle.cast(), detach: this);
  }

  /// Opens an encoder writing to [path], replacing any file there.
  /// [slots] frames may wait for the encoder before [addFrame] waits.
  ///
  /// Throws [VideoEncoderException] when the settings are not valid or
  /// this platform cannot encode them.
  factory open({
    required String path,
    required EncoderConfig config,
    int slots = 3,
  }) {
    if (config.problems case [final problem, ...]) {
      throw VideoEncoderException(.argument, problem);
    }
    if (slots <= 0) throw const VideoEncoderException(.argument, 'slots <= 0');
    if (vep_abi_version() != vepAbiVersion) {
      throw const VideoEncoderException(
        .unsupported,
        'native library does not match these bindings',
      );
    }
    late final VideoEncoder encoder;
    final callable = NativeCallable<VepCallback>.listener(
      (int _, int event, int code, int value) =>
          encoder._onEvent(event, code, value),
    );
    final arena = Arena();
    try {
      final native = arena<VepConfig>().ref
        ..width = config.width
        ..height = config.height
        ..codec = config.codec.index
        ..profile = config.profile.index
        ..color = config.color.index
        ..container = config.container.index
        ..bitrate = config.bitrate
        ..keyframe_interval_ms = config.keyframeInterval.inMilliseconds
        ..frame_rate = config.frameRate
        ..timescale = config.timescale
        ..slots = slots;
      final outCode = arena<Int32>();
      final handle = vep_encoder_open(
        path.toNativeUtf8(allocator: arena),
        arena<VepConfig>()..ref = native,
        0,
        callable.nativeFunction,
        outCode,
      );
      if (handle == nullptr) {
        callable.close();
        throw VideoEncoderException(
          VideoEncoderError._of(outCode.value),
          'cannot open the encoder for $path',
        );
      }
      return encoder = VideoEncoder._(path, config, handle, callable);
    } finally {
      arena.releaseAll();
    }
  }

  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<Void Function(Pointer<Void>)>>(
      vep_encoder_destroy,
    ),
  );

  final _done = Completer<void>();
  Completer<void>? _slot;
  var _closed = false;

  int get _frameBytes => config.width * config.height * 4;

  int _ticks(Duration time) =>
      (time.inMicroseconds * config.timescale / Duration.microsecondsPerSecond)
          .round();

  void _onEvent(int event, int code, int value) {
    switch (event) {
      case vepEventSlotFree:
        final slot = _slot;
        _slot = null;
        slot?.complete();
      case vepEventFinished || vepEventCancelled:
        _release();
        _done.complete();
      case vepEventFailed:
        final message = vep_encoder_error(_handle).toDartString();
        _release();
        _done.completeError(
          VideoEncoderException(VideoEncoderError._of(code), message),
        );
    }
  }

  // After the terminal event: nothing calls back any more.
  void _release() {
    if (_closed) return;
    _closed = true;
    _finalizer.detach(this);
    vep_encoder_destroy(_handle.cast());
    _callable.close();
    final slot = _slot;
    _slot = null;
    slot?.complete();
  }

  void _check(int code) {
    if (code == vepOk) return;
    final message = code == vepErrorState
        ? 'the encoder is finished, cancelled or failed'
        : 'the encoder refused the call';
    throw VideoEncoderException(VideoEncoderError._of(code), message);
  }

  /// Adds [rgba], `width × height × 4` bytes of straight or premultiplied
  /// opaque RGBA, shown from [at] until the next frame. Times must
  /// increase. Completes when the frame is queued.
  Future<void> addFrame(Uint8List rgba, {required Duration at}) async {
    if (rgba.length != _frameBytes) {
      throw VideoEncoderException(
        .argument,
        'frame has ${rgba.length} bytes, expected $_frameBytes',
      );
    }
    final pts = _ticks(at);
    while (true) {
      if (_closed) _check(vepErrorState);
      final code = vep_encoder_append(_handle, rgba.address, pts);
      if (code != vepErrorBusy) return _check(code);
      final slot = _slot ??= Completer<void>();
      await slot.future;
    }
  }

  /// Ends the video at [end], holding the last frame until then (without
  /// [end], the last frame lasts one frame at [EncoderConfig.frameRate]).
  /// Completes with [path] when the file is complete.
  Future<String> finish({Duration? end}) async {
    if (_closed) _check(vepErrorState);
    _check(vep_encoder_finish(_handle, end == null ? -1 : _ticks(end)));
    await _done.future;
    return path;
  }

  /// Drops the video and deletes its file. Completes when that is done;
  /// does nothing after the encoder has finished or failed.
  Future<void> cancel() async {
    if (_closed) return;
    vep_encoder_cancel(_handle);
    try {
      await _done.future;
    } on VideoEncoderException {
      // Failed while cancelling: the file is gone either way.
    }
  }
}
