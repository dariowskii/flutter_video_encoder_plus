import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';
import 'package:flutter_video_encoder_plus/src/offscreen_renderer.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

/// Thrown by [WidgetVideo.render] when its `isCancelled` says so; the
/// partial file is deleted.
class const WidgetVideoCancelled() implements Exception {
  /// Creates a [WidgetVideoCancelled].
  this;

  @override
  String toString() => 'WidgetVideoCancelled';
}

/// Turns a widget that is a function of time into a video file.
abstract final class WidgetVideo() {
  /// Renders `builder(t)` off screen for t = 0, 1/[fps], 2/[fps], … up to
  /// [duration], and encodes the frames into [path].
  ///
  /// The picture is [size] logical pixels at [pixelRatio], so the video
  /// is `size × pixelRatio` pixels (rounded; both must come out even).
  /// [config] sets codec, bitrate, container and the rest; its width,
  /// height and frame rate are replaced by the ones above.
  ///
  /// Rendering starts once the app has drawn its first frame (see
  /// [OffscreenRenderer.toImage]).
  ///
  /// [wrap] gives the off-screen widgets what an app normally provides
  /// (see [OffscreenRenderer.wrapFrom]). Load asynchronous pictures
  /// before calling, for example with `precacheImage`.
  ///
  /// [isStatic], when it returns true for a time t, promises that the
  /// frame at t looks like the one before: it is neither rendered nor
  /// encoded, and the previous frame is held instead. The file then has
  /// fewer frames and takes less time to make.
  ///
  /// [onProgress] gets 0..1 after each frame. [isCancelled] is asked
  /// before each frame: when it returns true the file is deleted and
  /// [WidgetVideoCancelled] is thrown.
  ///
  /// [audioFile] names a file whose first audio track is copied in.
  ///
  /// Parts of the picture that nothing paints are transparent. Without
  /// [EncoderConfig.alpha] they come out black: paint a background, or
  /// keep the alpha channel.
  ///
  /// Completes with [path] when the file is complete.
  static Future<String> render({
    required String path,
    required Size size,
    required Duration duration,
    required Widget Function(Duration t) builder,
    double pixelRatio = 1,
    int fps = 30,
    EncoderConfig? config,
    Widget Function(Widget child)? wrap,
    bool Function(Duration t)? isStatic,
    void Function(double progress)? onProgress,
    bool Function()? isCancelled,
    String? audioFile,
    EncoderBackend backend = .auto,
  }) async {
    if (duration <= Duration.zero) {
      throw const VideoEncoderException(.argument, 'duration must be > 0');
    }
    if (fps <= 0) throw const VideoEncoderException(.argument, 'fps <= 0');
    final renderer = OffscreenRenderer(
      size: size,
      pixelRatio: pixelRatio,
      wrap: wrap,
    );
    final settings = (config ?? const EncoderConfig(width: 2, height: 2))
        .copyWith(
          width: renderer.width,
          height: renderer.height,
          frameRate: fps,
        );
    // Frames on the fps grid strictly before the end; the last one is
    // held until `duration`.
    final frames = (duration.inMicroseconds * fps / 1000000).ceil();
    VideoEncoder? encoder;
    try {
      encoder = await VideoEncoder.open(
        path: path,
        config: settings,
        audioFile: audioFile,
        backend: backend,
      );
      for (var index = 0; index < frames; index++) {
        if (isCancelled?.call() ?? false) throw const WidgetVideoCancelled();
        final t = Duration(microseconds: index * 1000000 ~/ fps);
        // The first frame is always made: there is nothing to hold yet.
        final skip = index > 0 && (isStatic?.call(t) ?? false);
        if (!skip) {
          final image = await renderer.render(builder(t));
          final bytes = await _rgba(image);
          // Copied into native memory at once: the encoder works on this
          // frame while the next one renders.
          await encoder.addFrame(bytes, at: t);
        }
        onProgress?.call((index + 1) / frames);
      }
      final done = await encoder.finish(end: duration);
      encoder = null;
      return done;
    } finally {
      // Cancelled or failed: the encoder deletes its partial file.
      await encoder?.cancel();
      renderer.dispose();
    }
  }

  static Future<Uint8List> _rgba(ui.Image image) async {
    try {
      final data = await image.toByteData();
      if (data == null) {
        throw const VideoEncoderException(.io, 'could not read a frame back');
      }
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image.dispose();
    }
  }
}
