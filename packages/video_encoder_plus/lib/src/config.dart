import 'package:meta/meta.dart';

/// Video compression format.
enum VideoCodec() {
  /// H.264 / AVC: plays everywhere.
  h264,

  /// H.265 / HEVC: smaller files, narrower support.
  hevc,
}

/// Encoder profile, the feature set the decoder must support.
enum VideoProfile() {
  /// Widest compatibility, no B-frames.
  baseline,

  /// Middle ground.
  main,

  /// Best quality per bit; the default.
  high,
}

/// Colour space the frames are tagged with in the file.
enum VideoColorSpace() {
  /// ITU-R BT.709, the standard for HD video.
  bt709,

  /// ITU-R BT.601, for legacy SD pipelines.
  bt601,
}

/// File format the encoded stream is written into.
enum VideoContainer() {
  /// ISO MPEG-4 (`.mp4`).
  mp4,

  /// QuickTime (`.mov`), Apple platforms only.
  mov,
}

/// Settings of an AAC audio track made from PCM samples.
@immutable
class const AudioConfig({
  /// Samples per second of each channel: one of [sampleRates].
  final int sampleRate = 44100,

  /// 1 (mono) or 2 (stereo, interleaved left then right).
  final int channels = 2,

  /// Average bitrate of the AAC stream, in bits per second.
  final int bitrate = 128000,
}) {
  /// Creates an [AudioConfig].
  this;

  /// Sample rates an AAC track can have, in Hz.
  static const sampleRates = [
    7350,
    8000,
    11025,
    12000,
    16000,
    22050,
    24000,
    32000,
    44100,
    48000,
    64000,
    88200,
    96000,
  ];

  /// Largest audio bitrate accepted, in bits per second.
  static const maxBitrate = 0x7FFFFFFF;

  /// What is wrong with these settings; empty when they are usable.
  List<String> get problems => [
    if (!sampleRates.contains(sampleRate))
      'audio sampleRate $sampleRate is not an AAC rate ($sampleRates)',
    if (channels != 1 && channels != 2) 'audio channels must be 1 or 2',
    if (bitrate <= 0 || bitrate > maxBitrate)
      'audio bitrate must be between 1 and $maxBitrate',
  ];

  @override
  bool operator ==(Object other) =>
      other is AudioConfig &&
      other.sampleRate == sampleRate &&
      other.channels == channels &&
      other.bitrate == bitrate;

  @override
  int get hashCode => Object.hash(sampleRate, channels, bitrate);

  @override
  String toString() =>
      'AudioConfig(sampleRate: $sampleRate, channels: $channels, '
      'bitrate: $bitrate)';
}

/// Settings of one encoded video.
@immutable
class const EncoderConfig({
  /// Width of the encoded picture, in pixels. Must be even, at most
  /// [maxDimension].
  required final int width,

  /// Height of the encoded picture, in pixels. Must be even, at most
  /// [maxDimension].
  required final int height,

  /// Compression format.
  final VideoCodec codec = .h264,

  /// Encoder profile. HEVC has Main only: [VideoProfile.main] and
  /// [VideoProfile.high] both give Main, [VideoProfile.baseline] is
  /// refused.
  final VideoProfile profile = .high,

  /// Average bitrate, in bits per second.
  final int bitrate = 4000000,

  /// Longest time between two keyframes: at least a millisecond.
  final Duration keyframeInterval = const Duration(seconds: 2),

  /// Colour space the stream is tagged with.
  final VideoColorSpace color = .bt709,

  /// File format.
  final VideoContainer container = .mp4,

  /// Nominal frames per second: a hint for the encoder's rate control
  /// and the length of the last frame when no end time is given. Frames
  /// may still come at any times.
  final int frameRate = 30,

  /// Keeps the frames' alpha channel: HEVC in a QuickTime file, on Apple
  /// platforms only. Frames are then premultiplied RGBA, as Flutter reads
  /// them back.
  final bool alpha = false,

  /// An AAC track made from PCM samples given to
  /// `VideoEncoder.addAudio`; null for no such track.
  final AudioConfig? audio,
}) {
  /// Creates an [EncoderConfig].
  this;

  /// Largest width or height accepted, in pixels.
  static const maxDimension = 16384;

  /// Largest video bitrate accepted, in bits per second.
  static const maxBitrate = 0x7FFFFFFF;

  /// A copy with the given fields replaced. [clearAudio] removes [audio]
  /// (a null [audio] keeps it).
  EncoderConfig copyWith({
    int? width,
    int? height,
    VideoCodec? codec,
    VideoProfile? profile,
    int? bitrate,
    Duration? keyframeInterval,
    VideoColorSpace? color,
    VideoContainer? container,
    int? frameRate,
    bool? alpha,
    AudioConfig? audio,
    bool clearAudio = false,
  }) => EncoderConfig(
    width: width ?? this.width,
    height: height ?? this.height,
    codec: codec ?? this.codec,
    profile: profile ?? this.profile,
    bitrate: bitrate ?? this.bitrate,
    keyframeInterval: keyframeInterval ?? this.keyframeInterval,
    color: color ?? this.color,
    container: container ?? this.container,
    frameRate: frameRate ?? this.frameRate,
    alpha: alpha ?? this.alpha,
    audio: clearAudio ? null : audio ?? this.audio,
  );

  /// What is wrong with these settings; empty when they are usable.
  List<String> get problems => [
    if (width <= 0 || height <= 0) 'width and height must be positive',
    if (width > maxDimension || height > maxDimension)
      'width and height must be at most $maxDimension',
    if (width.isOdd || height.isOdd)
      'width and height must be even (got ${width}x$height)',
    if (bitrate <= 0 || bitrate > maxBitrate)
      'bitrate must be between 1 and $maxBitrate',
    if (keyframeInterval.inMilliseconds < 1 ||
        keyframeInterval.inMilliseconds > 0x7FFFFFFF)
      'keyframeInterval must be between 1 ms and about 24 days',
    if (frameRate <= 0 || frameRate > 1000)
      'frameRate must be between 1 and 1000',
    if (codec == .hevc && profile == .baseline) 'HEVC has no baseline profile',
    if (alpha && (codec != .hevc || container != .mov))
      'alpha needs codec hevc in container mov',
    ...?audio?.problems,
  ];

  @override
  bool operator ==(Object other) =>
      other is EncoderConfig &&
      other.width == width &&
      other.height == height &&
      other.codec == codec &&
      other.profile == profile &&
      other.bitrate == bitrate &&
      other.keyframeInterval == keyframeInterval &&
      other.color == color &&
      other.container == container &&
      other.frameRate == frameRate &&
      other.alpha == alpha &&
      other.audio == audio;

  @override
  int get hashCode => Object.hash(
    width,
    height,
    codec,
    profile,
    bitrate,
    keyframeInterval,
    color,
    container,
    frameRate,
    alpha,
    audio,
  );

  @override
  String toString() =>
      'EncoderConfig(${width}x$height, ${codec.name} ${profile.name}, '
      '$bitrate bps, keyframes every $keyframeInterval, ${color.name}, '
      '${container.name}, $frameRate fps${alpha ? ', alpha' : ''}'
      '${audio == null ? '' : ', $audio'})';
}
