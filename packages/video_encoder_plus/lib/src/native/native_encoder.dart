import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:video_encoder_plus/src/config.dart';
import 'package:video_encoder_plus/src/encoder.dart';
import 'package:video_encoder_plus/src/native/bindings.dart';

/// [VideoEncoder] on the platform's own encoder, through FFI.
final class NativeVideoEncoder._(
  @override final String path,
  @override final EncoderConfig config,
  @override final ({int width, int height}) outputSize,
  final Pointer<VepEncoder> _handle,
  final NativeCallable<VepCallback> _callable,
) implements VideoEncoder, Finalizable {
  /// Wraps an opened native encoder.
  this {
    _finalizer.attach(this, _handle.cast(), detach: this);
  }

  /// Opens a native encoder; [VideoEncoder.open] has checked the
  /// arguments.
  factory open({
    required String path,
    required EncoderConfig config,
    required String? audioFile,
    required int slots,
    int flags = 0,
  }) {
    if (vep_abi_version() != vepAbiVersion ||
        vep_config_size() != sizeOf<VepConfig>()) {
      throw const VideoEncoderException(
        .unsupported,
        'native library does not match these bindings',
      );
    }
    late final NativeVideoEncoder encoder;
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
        ..slots = slots
        ..alpha = config.alpha ? 1 : 0
        ..flags = flags
        ..audio_sample_rate = config.audio?.sampleRate ?? 0
        ..audio_channels = config.audio?.channels ?? 0
        ..audio_bitrate = config.audio?.bitrate ?? 0;
      final outCode = arena<Int32>();
      final handle = vep_encoder_open(
        path.toNativeUtf8(allocator: arena),
        arena<VepConfig>()..ref = native,
        audioFile?.toNativeUtf8(allocator: arena) ?? nullptr,
        0,
        callable.nativeFunction,
        outCode,
      );
      if (handle == nullptr) {
        callable.close();
        throw VideoEncoderException(
          VideoEncoderErrorCode.of(outCode.value),
          'cannot open the encoder for $path',
        );
      }
      final width = arena<Int32>();
      final height = arena<Int32>();
      vep_encoder_output_size(handle, width, height);
      return encoder = NativeVideoEncoder._(
        path,
        config,
        (width: width.value, height: height.value),
        handle,
        callable,
      );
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
          VideoEncoderException(VideoEncoderErrorCode.of(code), message),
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
    throw VideoEncoderException(VideoEncoderErrorCode.of(code), message);
  }

  @override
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

  @override
  Future<void> addAudio(Int16List samples) async {
    final channels = config.audio?.channels;
    if (channels == null) {
      throw const VideoEncoderException(
        .state,
        'the encoder has no PCM audio track (EncoderConfig.audio)',
      );
    }
    if (samples.length % channels != 0) {
      throw VideoEncoderException(
        .argument,
        '${samples.length} samples do not split into $channels channels',
      );
    }
    if (_closed) _check(vepErrorState);
    _check(
      vep_encoder_append_audio(
        _handle,
        samples.address,
        samples.length ~/ channels,
      ),
    );
  }

  @override
  Future<String> finish({Duration? end}) async {
    if (_closed) _check(vepErrorState);
    _check(vep_encoder_finish(_handle, end == null ? -1 : _ticks(end)));
    await _done.future;
    return path;
  }

  @override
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
