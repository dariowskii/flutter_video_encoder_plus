import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:video_encoder_plus/src/config.dart';
import 'package:video_encoder_plus/src/ffmpeg/ffmpeg_encoder.dart';
import 'package:video_encoder_plus/src/native/bindings.dart';
import 'package:video_encoder_plus/src/native/native_encoder.dart';

/// Why the encoder refused a call or failed.
enum VideoEncoderErrorCode() {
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

  /// The error a native result code stands for.
  static VideoEncoderErrorCode of(int code) => switch (code) {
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
  final VideoEncoderErrorCode code,

  /// Details, possibly from the platform encoder.
  final String message,
) implements Exception {
  /// Creates a [VideoEncoderException].
  this;

  @override
  String toString() => 'VideoEncoderException(${code.name}): $message';
}

/// Which implementation encodes.
enum EncoderBackend() {
  /// The platform's own encoder where there is one (iOS, macOS,
  /// Android), else [ffmpeg].
  auto,

  /// The platform's own encoder, through FFI.
  native,

  /// A system `ffmpeg` process (desktop only).
  ffmpeg,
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
/// final encoder = await VideoEncoder.open(path: out, config: config);
/// await encoder.addFrame(first, at: Duration.zero);
/// await encoder.addFrame(second, at: const Duration(seconds: 2));
/// await encoder.finish(end: const Duration(seconds: 5));
/// ```
abstract interface class VideoEncoder() {
  /// Opens an encoder writing to [path], replacing any file there.
  ///
  /// [audioFile] names a file whose first audio track is copied into the
  /// video as is; it cannot be combined with [EncoderConfig.audio].
  /// [slots] frames may wait for the encoder before [addFrame] waits.
  ///
  /// Throws [VideoEncoderException] when the settings are not valid or
  /// the backend cannot encode them.
  static Future<VideoEncoder> open({
    required String path,
    required EncoderConfig config,
    String? audioFile,
    int slots = 3,
    EncoderBackend backend = .auto,
  }) async {
    if (config.problems case [final problem, ...]) {
      throw VideoEncoderException(.argument, problem);
    }
    if (slots <= 0) throw const VideoEncoderException(.argument, 'slots <= 0');
    if (audioFile != null && config.audio != null) {
      throw const VideoEncoderException(
        .argument,
        'give either audioFile or config.audio, not both',
      );
    }
    final folder = File(path).parent;
    if (!folder.existsSync()) {
      throw VideoEncoderException(.io, 'no such folder: ${folder.path}');
    }
    final native = Platform.isIOS || Platform.isMacOS || Platform.isAndroid;
    return await switch (backend) {
      .native when !native => throw const VideoEncoderException(
        .unsupported,
        'no native encoder on this platform; use the ffmpeg backend',
      ),
      .ffmpeg => FfmpegVideoEncoder.open(
        path: path,
        config: config,
        audioFile: audioFile,
      ),
      .auto when !native => FfmpegVideoEncoder.open(
        path: path,
        config: config,
        audioFile: audioFile,
      ),
      _ => NativeVideoEncoder.open(
        path: path,
        config: config,
        audioFile: audioFile,
        slots: slots,
      ),
    };
  }

  /// File being written.
  String get path;

  /// Settings of the video.
  EncoderConfig get config;

  /// Size of the picture in the file. It equals the configured size,
  /// unless the platform encoder needed it padded (Android, sizes not a
  /// multiple of 16): then it is larger and the extra rows and columns
  /// repeat the frame's edge.
  ({int width, int height}) get outputSize;

  /// Adds [rgba], `width × height × 4` bytes of RGBA (premultiplied when
  /// [EncoderConfig.alpha] is set, otherwise opaque), shown from [at]
  /// until the next frame. Times must increase. Completes when the frame
  /// is queued.
  Future<void> addFrame(Uint8List rgba, {required Duration at});

  /// Adds interleaved 16-bit PCM [samples] to the audio track of
  /// [EncoderConfig.audio]. They follow the previous samples without a
  /// gap, the first at time zero; audio past the end of the video is
  /// dropped.
  Future<void> addAudio(Int16List samples);

  /// Ends the video at [end], holding the last frame until then (without
  /// [end], the last frame lasts one frame at [EncoderConfig.frameRate]).
  /// Completes with [path] when the file is complete.
  Future<String> finish({Duration? end});

  /// Drops the video and deletes its file. Completes when that is done;
  /// does nothing after the encoder has finished or failed.
  Future<void> cancel();
}
