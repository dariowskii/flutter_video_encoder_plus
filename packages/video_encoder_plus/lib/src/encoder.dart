import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:video_encoder_plus/src/config.dart';
import 'package:video_encoder_plus/src/ffmpeg/ffmpeg_encoder.dart';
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
  encoder,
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
/// try {
///   await encoder.addFrame(first, at: Duration.zero);
///   await encoder.addFrame(second, at: const Duration(seconds: 2));
///   await encoder.finish(end: const Duration(seconds: 5));
/// } on Object {
///   await encoder.cancel();
///   rethrow;
/// }
/// ```
///
/// Always end an encoder with [finish] or [cancel]: an open encoder holds
/// native resources and keeps the isolate alive, so a command-line
/// program that forgets one does not exit.
///
/// Implement this interface only for fakes in tests: members may be
/// added in minor releases.
abstract interface class VideoEncoder() {
  /// How far the audio given to [addAudio] may run past the last frame.
  static const maxAudioLead = Duration(seconds: 10);

  /// Opens an encoder writing to [path]. A file already there is
  /// replaced once the settings and the audio source are accepted; a
  /// refused open leaves it alone.
  ///
  /// [audioFile] names a file whose first audio track goes into the
  /// video: on the native backends an AAC track is copied as is and other
  /// formats are encoded to AAC; the ffmpeg backend always re-encodes it,
  /// to 44.1 kHz stereo AAC. It cannot be combined with
  /// [EncoderConfig.audio]. [slots] frames (1 to 64) may wait for the
  /// encoder before [addFrame] waits.
  ///
  /// Throws [VideoEncoderException] when the settings are not valid or
  /// the backend cannot encode them; its message says why.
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
    if (slots < 1 || slots > 64) {
      throw VideoEncoderException(
        .argument,
        'slots must be 1 to 64 (got $slots)',
      );
    }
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
  /// until the next frame. Times must not be negative and must increase.
  /// The video starts with its first frame: that one is shown from zero,
  /// whatever its [at]. Completes when the frame is queued.
  ///
  /// When the encoder has failed, throws the [VideoEncoderException] that
  /// says why.
  Future<void> addFrame(Uint8List rgba, {required Duration at});

  /// Adds interleaved 16-bit PCM [samples] to the audio track of
  /// [EncoderConfig.audio]. They follow the previous samples without a
  /// gap, the first at time zero; audio past the end of the video is
  /// dropped.
  ///
  /// Give audio in step with the frames: the samples added so far may
  /// end at most [maxAudioLead] after the last frame's time (after zero
  /// before the first frame). Samples that would go further are refused
  /// with [VideoEncoderErrorCode.argument], so memory stays bounded; add
  /// frames first. To hold a picture under longer audio, add the same
  /// frame again.
  Future<void> addAudio(Int16List samples);

  /// Ends the video at [end], holding the last frame until then. Without
  /// [end], or with an [end] at or before the last frame's time, the last
  /// frame lasts one frame at [EncoderConfig.frameRate]. Completes with
  /// [path] when the file is complete.
  ///
  /// Throws [VideoEncoderException] when the encoder fails, and with
  /// [VideoEncoderErrorCode.state] when [cancel] was called meanwhile:
  /// then there is no file.
  Future<String> finish({Duration? end});

  /// Drops the video and deletes its file, also while [finish] is
  /// pending unless the file was already complete: then [finish] returns
  /// it and the file stays. Completes when that is done; does nothing
  /// after the encoder has finished or failed.
  Future<void> cancel();
}
