import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:video_encoder_plus/src/config.dart';
import 'package:video_encoder_plus/src/encoder.dart';
import 'package:video_encoder_plus/src/ffmpeg/ffmpeg_tool.dart';
import 'package:video_encoder_plus/src/ffmpeg/matroska.dart';
import 'package:video_encoder_plus/src/timing.dart';

/// [path] as an argument ffmpeg reads as a local file and nothing else:
/// absolute, and with the `file:` protocol named, so a name that starts
/// with `-` is not taken for an option and one with a `:` is not taken
/// for another protocol.
String ffmpegFile(String path) => 'file:${File(path).absolute.path}';

/// Inputs may only use these protocols: a file that is really a playlist
/// cannot make ffmpeg fetch URLs (it can still name other local files).
const ffmpegInputProtocols = ['-protocol_whitelist', 'file,pipe'];

/// [VideoEncoder] on a system `ffmpeg` process, for desktops without a
/// native backend (Windows, Linux), or when asked for.
///
/// Frames and PCM go to ffmpeg's stdin as one Matroska stream, each
/// frame with its own time. A frame is held back until the next one
/// arrives, or until [finish], which gives the last one its exact
/// length. Audio is written only up to the video already written, so
/// the end of the video can cut it. The audio of a file is decoded to
/// PCM by a second ffmpeg process, read as the video needs it.
///
/// Calls run one at a time, in order. [cancel] does not wait for them:
/// it kills ffmpeg, and a call in flight then throws
/// [VideoEncoderErrorCode.state].
final class FfmpegVideoEncoder._(
  @override final String path,
  @override final EncoderConfig config,
  final Process _process,
  final ({int sampleRate, int channels})? _audio,
  final _PcmReader? _file,
) implements VideoEncoder {
  /// Wraps a started process.
  this {
    _process.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .listen((line) {
          _log.add(line);
          if (_log.length > 20) _log.removeAt(0);
        });
    unawaited(_process.stdout.drain<void>());
    // Write errors surface where they happen (flush); this one only
    // keeps a dead pipe from becoming an unhandled error.
    unawaited(_process.stdin.done.catchError((Object _) {}));
  }

  /// Audio decoded from a file: AAC at this rate, stereo.
  static const ({int sampleRate, int channels}) fileAudio = (
    sampleRate: 44100,
    channels: 2,
  );

  /// Starts ffmpeg; [VideoEncoder.open] has checked the arguments.
  static Future<FfmpegVideoEncoder> open({
    required String path,
    required EncoderConfig config,
    required String? audioFile,
  }) async {
    if (config.alpha) {
      throw const VideoEncoderException(
        .unsupported,
        'video with alpha needs the native backend on Apple platforms',
      );
    }
    if (config.codec == .hevc && config.profile == .baseline) {
      throw const VideoEncoderException(
        .unsupported,
        'HEVC has no baseline profile',
      );
    }
    final tool = await FfmpegTool.find();
    final video = config.codec == .hevc ? 'libx265' : 'libx264';
    final sound = config.audio != null || audioFile != null;
    for (final encoder in [video, if (sound) 'aac']) {
      if (!tool.encoders.contains(encoder)) {
        throw VideoEncoderException(
          .unsupported,
          'this ffmpeg has no $encoder encoder',
        );
      }
    }
    _PcmReader? file;
    if (audioFile != null) file = await _PcmReader.open(tool, audioFile);
    // ffmpeg would replace the file only when it starts writing; remove
    // it now, as the native backends do once the settings are accepted.
    try {
      await File(path).delete();
    } on FileSystemException {
      // Nothing there.
    }
    final audio = switch (config.audio) {
      final AudioConfig a => (sampleRate: a.sampleRate, channels: a.channels),
      null when file != null => fileAudio,
      null => null,
    };
    final Process process;
    try {
      process = await Process.start(
        tool.executable,
        _arguments(path, config, audio != null, video),
      );
    } on ProcessException catch (error) {
      await file?.cancel();
      throw VideoEncoderException(.encoder, 'cannot start ffmpeg: $error');
    }
    final encoder = FfmpegVideoEncoder._(path, config, process, audio, file);
    await encoder._write([
      Matroska.header(width: config.width, height: config.height, audio: audio),
    ]);
    return encoder;
  }

  static List<String> _arguments(
    String path,
    EncoderConfig config,
    bool audio,
    String video,
  ) {
    final bt601 = config.color == .bt601;
    final tag = bt601 ? 'smpte170m' : 'bt709';
    final matrix = bt601 ? 'bt601' : 'bt709';
    final format = config.container == .mov ? 'mov' : 'mp4';
    // Converted with the matrix, then tagged: ffmpeg 9 ignores the
    // -colorspace family of output flags for these encoders.
    final filter =
        'scale=out_color_matrix=$matrix:out_range=tv,'
        'setparams=colorspace=$tag:color_primaries=$tag:color_trc=$tag:'
        'range=tv,format=yuv420p';
    final seconds = config.keyframeInterval.inMicroseconds / 1e6;
    return [
      '-hide_banner',
      '-loglevel',
      'error',
      '-y',
      '-nostdin',
      ...ffmpegInputProtocols,
      '-f',
      'matroska',
      '-i',
      'pipe:0',
      '-map',
      '0:v:0',
      if (audio) ...['-map', '0:a:0'],
      '-c:v',
      video,
      // x265 knows main, not high: HEVC is Main on every backend.
      '-profile:v',
      if (config.codec == .hevc) 'main' else config.profile.name,
      '-b:v',
      '${config.bitrate}',
      // Keyframes by time, as on the native backends; -g only caps them.
      '-force_key_frames',
      'expr:gte(t,n_forced*$seconds)',
      '-g',
      '${(seconds * config.frameRate).ceil().clamp(1, 1 << 20)}',
      '-vf',
      filter,
      '-fps_mode',
      'passthrough',
      '-video_track_timescale',
      '$encoderTimescale',
      if (config.codec == .hevc) ...[
        '-tag:v',
        'hvc1', // plays on Apple devices
        '-x265-params',
        'log-level=error',
      ],
      if (audio) ...[
        '-c:a',
        'aac',
        '-b:a',
        '${config.audio?.bitrate ?? 128000}',
      ],
      '-f',
      format,
      ffmpegFile(path),
    ];
  }

  @override
  ({int width, int height}) get outputSize =>
      (width: config.width, height: config.height);

  final _log = <String>[];
  Future<void> _queue = Future.value();
  var _closed = false;
  var _cancelled = false;
  VideoEncoderException? _failure;

  // The frame not yet written: it lasts until the next one or the end.
  Uint8List? _held;
  var _heldUs = 0;
  int? _lastUs;
  // Audio frames (samples per channel) given to addAudio so far.
  var _audioFramesGiven = 0;
  int? _lastTick;
  var _sentFirst = false;

  // PCM given to addAudio and not yet written, from _pendingOffset
  // samples into the first chunk.
  final _pending = <Int16List>[];
  var _pendingOffset = 0;
  var _audioFrames = 0; // frames written to the stream
  var _audioGiven = false;

  int get _frameBytes => config.width * config.height * 4;

  // One call at a time, in the order made.
  Future<T> _serial<T>(Future<T> Function() task) {
    final result = _queue.then((_) => task());
    _queue = result.then<void>((_) {}, onError: (Object _) {});
    return result;
  }

  static const _cancelledError = VideoEncoderException(
    .state,
    'cancelled before the file was finished',
  );

  void _checkOpen() {
    if (_cancelled) throw _cancelledError;
    if (_closed) {
      throw _failure ??
          const VideoEncoderException(
            .state,
            'the encoder is finished, cancelled or failed',
          );
    }
  }

  Future<void> _write(List<Uint8List> parts) async {
    try {
      for (final part in parts) {
        if (part.isNotEmpty) _process.stdin.add(part);
      }
      await _process.stdin.flush();
    } on Object {
      throw await _failed();
    }
  }

  // ffmpeg went away (or was killed by cancel): make sure it is gone,
  // drop the file, explain.
  Future<VideoEncoderException> _failed() async {
    if (_cancelled) return _cancelledError;
    _closed = true;
    _process.kill(ProcessSignal.sigkill);
    final code = await _process.exitCode;
    await _file?.cancel();
    await _delete();
    if (_cancelled) return _cancelledError;
    return _failure = VideoEncoderException(
      .encoder,
      'ffmpeg failed ($code): ${_log.join('\n')}',
    );
  }

  Future<void> _delete() async {
    try {
      await File(path).delete();
    } on FileSystemException {
      // Never written.
    }
  }

  @override
  Future<void> addFrame(Uint8List rgba, {required Duration at}) async {
    if (rgba.length != _frameBytes) {
      throw VideoEncoderException(
        .argument,
        'frame has ${rgba.length} bytes, expected $_frameBytes',
      );
    }
    final copy = Uint8List.fromList(rgba);
    await _serial(() async {
      _checkOpen();
      final us = at.inMicroseconds;
      if (us < 0) {
        throw VideoEncoderException(.argument, 'frame time $at is negative');
      }
      if (_lastUs case final last? when us <= last) {
        throw VideoEncoderException(
          .argument,
          'frame times must increase (got $at after '
          '${Duration(microseconds: last)})',
        );
      }
      // The first frame starts the video, at zero. The MP4 or QuickTime
      // file counts in encoderTimescale ticks: frames on the same tick
      // would collide there.
      final tick = _sentFirst ? ticksOf(at) : 0;
      if (_lastTick case final lastTick? when tick <= lastTick) {
        throw VideoEncoderException(
          .argument,
          'frames at ${Duration(microseconds: _lastUs!)} and $at are closer '
          'than 1/$encoderTimescale s',
        );
      }
      _lastUs = us;
      _lastTick = tick;
      if (_held case final held?) {
        await _write(
          Matroska.blockParts(
            track: Matroska.videoTrack,
            timeUs: _heldUs,
            data: held,
          ),
        );
      }
      _held = copy;
      _heldUs = _sentFirst ? us : 0;
      _sentFirst = true;
      await _pumpAudio(_heldUs);
    });
  }

  @override
  Future<void> addAudio(Int16List samples) async {
    final audio = config.audio;
    if (audio == null) {
      throw const VideoEncoderException(
        .state,
        'addAudio needs EncoderConfig.audio',
      );
    }
    if (samples.length % audio.channels != 0) {
      throw VideoEncoderException(
        .argument,
        '${samples.length} samples do not split into ${audio.channels} '
        'channels',
      );
    }
    final copy = Int16List.fromList(samples);
    await _serial(() async {
      _checkOpen();
      if (copy.isEmpty) return;
      final frames = copy.length ~/ audio.channels;
      checkAudioLead(
        given: _audioFramesGiven,
        samples: frames,
        sampleRate: audio.sampleRate,
        videoUs: _held == null ? 0 : _heldUs,
      );
      _audioFramesGiven += frames;
      _audioGiven = true;
      _pending.add(copy);
      await _pumpAudio(_held == null ? 0 : _heldUs);
    });
  }

  // Audio frames before us microseconds, rounded up.
  int _framesBefore(int us, int rate) =>
      (us * rate + Duration.microsecondsPerSecond - 1) ~/
      Duration.microsecondsPerSecond;

  // Writes the audio that starts before us microseconds, in blocks of
  // up to 4096 frames.
  Future<void> _pumpAudio(int us) async {
    final audio = _audio;
    if (audio == null) return;
    final limit = _framesBefore(us, audio.sampleRate);
    while (_audioFrames < limit) {
      final want = (limit - _audioFrames).clamp(0, 4096);
      final samples = _file != null
          ? await _file.read(want * audio.channels)
          : _takePending(want * audio.channels);
      if (samples.isEmpty) return;
      final frames = samples.length ~/ audio.channels;
      await _write(
        Matroska.blockParts(
          track: Matroska.audioTrack,
          timeUs:
              _audioFrames * Duration.microsecondsPerSecond ~/ audio.sampleRate,
          data: samples.buffer.asUint8List(
            samples.offsetInBytes,
            samples.lengthInBytes,
          ),
        ),
      );
      _audioFrames += frames;
    }
  }

  // Up to count samples from what addAudio gave.
  Int16List _takePending(int count) {
    final out = Int16List(count);
    var filled = 0;
    while (filled < count && _pending.isNotEmpty) {
      final first = _pending.first;
      final n = (first.length - _pendingOffset).clamp(0, count - filled);
      out.setRange(filled, filled + n, first, _pendingOffset);
      filled += n;
      _pendingOffset += n;
      if (_pendingOffset == first.length) {
        _pending.removeAt(0);
        _pendingOffset = 0;
      }
    }
    return filled == count ? out : Int16List.sublistView(out, 0, filled);
  }

  @override
  Future<String> finish({Duration? end}) => _serial(() async {
    _checkOpen();
    final held = _held;
    if (held == null) {
      await _abandon();
      throw const VideoEncoderException(.argument, 'no frames were written');
    }
    final frameUs = Duration.microsecondsPerSecond ~/ config.frameRate;
    final endUs = end != null && end.inMicroseconds > _heldUs
        ? end.inMicroseconds
        : _heldUs + frameUs;
    await _write(
      Matroska.blockParts(
        track: Matroska.videoTrack,
        timeUs: _heldUs,
        data: held,
        durationUs: endUs - _heldUs,
      ),
    );
    _held = null;
    // A PCM track never fed: silence as long as the video, as on the
    // native backends.
    if (_audio case final audio? when _file == null && !_audioGiven) {
      final frames = _framesBefore(endUs, audio.sampleRate);
      _pending.add(Int16List(frames * audio.channels));
    }
    await _pumpAudio(endUs);
    await _file?.cancel();
    _closed = true;
    try {
      await _process.stdin.close();
    } on Object {
      // Reported below by the exit code.
    }
    final code = await _process.exitCode;
    if (_cancelled) throw _cancelledError;
    if (code != 0) {
      await _delete();
      throw _failure = VideoEncoderException(
        .encoder,
        'ffmpeg failed ($code): ${_log.join('\n')}',
      );
    }
    _finished = true;
    return path;
  });

  @override
  Future<void> cancel() async {
    // After a finish that completed, or a failure, there is nothing to
    // drop; while finish is pending, cancel wins and finish throws.
    if (_cancelled || _finished || _failure != null) return;
    _cancelled = true;
    await _abandon();
  }

  var _finished = false;

  Future<void> _abandon() async {
    _closed = true;
    _process.kill(ProcessSignal.sigkill);
    await _process.exitCode;
    await _file?.cancel();
    await _delete();
  }
}

/// The first audio track of a file as 16-bit stereo PCM at 44.1 kHz,
/// decoded by ffmpeg and read as needed: a long song is not held in
/// memory for a short video.
final class _PcmReader._(final Process _process) {
  /// Wraps a started decoder.
  this {
    _subscription = _process.stdout.listen(
      (chunk) {
        _chunks.add(chunk);
        _buffered += chunk.length;
        if (_buffered >= _wanted) _subscription.pause();
        _wake();
      },
      onDone: () {
        _done = true;
        _wake();
      },
    );
    unawaited(_process.stderr.drain<void>());
  }

  /// Starts decoding [file]; throws [VideoEncoderErrorCode.io] when it
  /// cannot be read and [VideoEncoderErrorCode.argument] when it has no
  /// audio.
  static Future<_PcmReader> open(FfmpegTool tool, String file) async {
    if (!File(file).existsSync()) {
      throw VideoEncoderException(.io, 'no such file: $file');
    }
    final Process process;
    try {
      process = await Process.start(tool.executable, [
        '-hide_banner',
        '-loglevel',
        'error',
        '-nostdin',
        ...ffmpegInputProtocols,
        '-i',
        ffmpegFile(file),
        '-map',
        '0:a:0',
        '-f',
        's16le',
        '-ac',
        '${FfmpegVideoEncoder.fileAudio.channels}',
        '-ar',
        '${FfmpegVideoEncoder.fileAudio.sampleRate}',
        'pipe:1',
      ]);
    } on ProcessException catch (error) {
      throw VideoEncoderException(.encoder, 'cannot start ffmpeg: $error');
    }
    final reader = _PcmReader._(process);
    // Decoded audio, or an exit without any: no audio track (or not a
    // media file).
    await reader._fill(2);
    if (reader._buffered == 0) {
      await reader.cancel();
      throw VideoEncoderException(.argument, 'no audio track in $file');
    }
    return reader;
  }

  late final StreamSubscription<List<int>> _subscription;
  final _chunks = <List<int>>[];
  var _offset = 0; // bytes already read from the first chunk
  var _buffered = 0;
  var _wanted = 0;
  var _done = false;
  Completer<void>? _waiting;

  void _wake() {
    final waiting = _waiting;
    _waiting = null;
    waiting?.complete();
  }

  Future<void> _fill(int bytes) async {
    _wanted = bytes;
    while (_buffered < bytes && !_done) {
      _subscription.resume();
      await (_waiting ??= Completer<void>()).future;
    }
  }

  /// Up to [count] samples, whole frames only; fewer only at the end of
  /// the file, where a partial frame is dropped.
  Future<Int16List> read(int count) async {
    await _fill(count * 2);
    const frameBytes = 2 * 2; // stereo, 16-bit
    final bytes = (count * 2).clamp(0, _buffered - _buffered % frameBytes);
    final out = Uint8List(bytes);
    var filled = 0;
    while (filled < bytes) {
      final first = _chunks.first;
      final n = (first.length - _offset).clamp(0, bytes - filled);
      out.setRange(filled, filled + n, first, _offset);
      filled += n;
      _offset += n;
      if (_offset == first.length) {
        _chunks.removeAt(0);
        _offset = 0;
      }
    }
    _buffered -= bytes;
    return out.buffer.asInt16List();
  }

  /// Stops the decoder.
  Future<void> cancel() async {
    _process.kill(ProcessSignal.sigkill);
    await _subscription.cancel();
    // onDone no longer fires: release a read that is waiting.
    _done = true;
    _wake();
    await _process.exitCode;
  }
}
