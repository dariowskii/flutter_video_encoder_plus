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
class const AudioConfig({
  /// Samples per second of each channel.
  final int sampleRate = 44100,

  /// 1 (mono) or 2 (stereo, interleaved left then right).
  final int channels = 2,

  /// Average bitrate of the AAC stream, in bits per second.
  final int bitrate = 128000,
}) {
  /// Creates an [AudioConfig].
  this;

  /// What is wrong with these settings; empty when they are usable.
  List<String> get problems => [
    if (sampleRate <= 0) 'audio sampleRate must be positive',
    if (channels != 1 && channels != 2) 'audio channels must be 1 or 2',
    if (bitrate <= 0) 'audio bitrate must be positive',
  ];
}

/// Settings of one encoded video.
class const EncoderConfig({
  /// Width of the encoded picture, in pixels. Must be even.
  required final int width,

  /// Height of the encoded picture, in pixels. Must be even.
  required final int height,

  /// Compression format.
  final VideoCodec codec = .h264,

  /// Encoder profile.
  final VideoProfile profile = .high,

  /// Average bitrate, in bits per second.
  final int bitrate = 4000000,

  /// Longest time between two keyframes.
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

  /// A copy with the given fields replaced.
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
    audio: audio ?? this.audio,
  );

  /// What is wrong with these settings; empty when they are usable.
  List<String> get problems => [
    if (width <= 0 || height <= 0) 'width and height must be positive',
    if (width.isOdd || height.isOdd)
      'width and height must be even (got ${width}x$height)',
    if (bitrate <= 0) 'bitrate must be positive',
    if (keyframeInterval <= Duration.zero) 'keyframeInterval must be positive',
    if (frameRate <= 0) 'frameRate must be positive',
    if (alpha && (codec != .hevc || container != .mov))
      'alpha needs codec hevc in container mov',
    ...?audio?.problems,
  ];

  /// Ticks per second of the timestamps sent to the encoder: a multiple
  /// of [frameRate], so frames on the nominal grid get exact times.
  int get timescale => frameRate * 100;
}
