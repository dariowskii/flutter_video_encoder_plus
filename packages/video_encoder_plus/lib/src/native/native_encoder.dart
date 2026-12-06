import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:video_encoder_plus/src/config.dart';
import 'package:video_encoder_plus/src/encoder.dart';
import 'package:video_encoder_plus/src/native/bindings.dart';
import 'package:video_encoder_plus/src/native/codes.dart';
import 'package:video_encoder_plus/src/timing.dart';

/// How a native encoder ended.
enum _Outcome() {
  finished,
  cancelled,
}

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
    // A failure may arrive while nobody awaits the end (the caller is
    // still adding frames): keep it from being an unhandled error. It is
    // stored and thrown by the next call.
    _done.future.ignore();
  }

  /// Opens a native encoder; [VideoEncoder.open] has checked the
  /// arguments. [testFailFrame] > 0 makes the encoder fail when that
  /// frame (1 = the first) is written: tests only.
  factory open({
    required String path,
    required EncoderConfig config,
    required String? audioFile,
    required int slots,
    int flags = 0,
    int testFailFrame = 0,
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
        ..timescale = encoderTimescale
        ..slots = slots
        ..alpha = config.alpha ? 1 : 0
        ..flags = flags
        ..test_fail_frame = testFailFrame
        ..audio_sample_rate = config.audio?.sampleRate ?? 0
        ..audio_channels = config.audio?.channels ?? 0
        ..audio_bitrate = config.audio?.bitrate ?? 0;
      final outCode = arena<Int32>();
      const errorCapacity = 256;
      final outError = arena<Uint8>(errorCapacity).cast<Utf8>();
      final handle = vep_encoder_open(
        path.toNativeUtf8(allocator: arena),
        arena<VepConfig>()..ref = native,
        audioFile?.toNativeUtf8(allocator: arena) ?? nullptr,
        0,
        callable.nativeFunction,
        outCode,
        outError,
        errorCapacity,
      );
      if (handle == nullptr) {
        callable.close();
        final why = outError.toDartString();
        throw VideoEncoderException(
          errorCodeOf(outCode.value),
          'cannot open the encoder for $path: '
          '${why.isEmpty ? 'refused' : why}',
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

  final _done = Completer<_Outcome>();
  Completer<void>? _slot;
  var _closed = false;
  VideoEncoderException? _failure;

  // Caller side: the last frame time given, and its tick.
  Duration? _lastAt;
  // Audio frames (samples per channel) added so far.
  var _audioFrames = 0;
  int? _lastTick;

  int get _frameBytes => config.width * config.height * 4;

  void _onEvent(int event, int code, int value) {
    switch (event) {
      case vepEventSlotFree:
        final slot = _slot;
        _slot = null;
        slot?.complete();
      case vepEventFinished:
        _release();
        _done.complete(.finished);
      case vepEventCancelled:
        _release();
        _done.complete(.cancelled);
      case vepEventFailed:
        final message = vep_encoder_error(_handle).toDartString();
        final failure = VideoEncoderException(errorCodeOf(code), message);
        _failure = failure;
        _release();
        _done.completeError(failure);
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

  // The reason the encoder cannot take calls any more.
  Never _throwClosed() {
    throw _failure ??
        const VideoEncoderException(
          .state,
          'the encoder is finished, cancelled or failed',
        );
  }

  Future<void> _check(int code) async {
    if (code == vepOk) return;
    if (code == vepErrorState) {
      // The encoder has already stopped: finished, cancelled or failed.
      // Its event may still be on its way; wait for it, so a failure is
      // thrown as itself and not as a bare state error.
      try {
        await _done.future;
      } on VideoEncoderException {
        // Stored in _failure.
      }
      _throwClosed();
    }
    throw VideoEncoderException(
      errorCodeOf(code),
      'the encoder refused the call',
    );
  }

  @override
  Future<void> addFrame(Uint8List rgba, {required Duration at}) async {
    if (rgba.length != _frameBytes) {
      throw VideoEncoderException(
        .argument,
        'frame has ${rgba.length} bytes, expected $_frameBytes',
      );
    }
    if (_closed) _throwClosed();
    if (at.isNegative) {
      throw VideoEncoderException(.argument, 'frame time $at is negative');
    }
    final lastAt = _lastAt;
    if (lastAt != null && at <= lastAt) {
      throw VideoEncoderException(
        .argument,
        'frame times must increase (got $at after $lastAt)',
      );
    }
    // The first frame starts the video, at zero.
    final tick = lastAt == null ? 0 : ticksOf(at);
    if (_lastTick case final last? when tick <= last) {
      throw VideoEncoderException(
        .argument,
        'frames at $lastAt and $at are closer than 1/$encoderTimescale s',
      );
    }
    while (true) {
      if (_closed) _throwClosed();
      final code = vep_encoder_append(_handle, rgba.address, tick);
      if (code != vepErrorBusy) {
        // Only a frame the encoder took sets the time to beat.
        if (code == vepOk) {
          _lastAt = at;
          _lastTick = tick;
        }
        return await _check(code);
      }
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
    if (_closed) _throwClosed();
    final frames = samples.length ~/ channels;
    checkAudioLead(
      given: _audioFrames,
      samples: frames,
      sampleRate: config.audio!.sampleRate,
      videoUs: switch (_lastTick) {
        null => 0,
        final tick => tick * Duration.microsecondsPerSecond ~/ encoderTimescale,
      },
    );
    _audioFrames += frames;
    await _check(
      vep_encoder_append_audio(
        _handle,
        samples.address,
        samples.length ~/ channels,
      ),
    );
  }

  @override
  Future<String> finish({Duration? end}) async {
    if (_closed) _throwClosed();
    await _check(vep_encoder_finish(_handle, end == null ? -1 : ticksOf(end)));
    final outcome = await _done.future;
    if (outcome == .cancelled) {
      throw const VideoEncoderException(
        .state,
        'cancelled before the file was finished',
      );
    }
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
