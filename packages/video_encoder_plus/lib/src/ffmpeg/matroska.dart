import 'dart:typed_data';

/// Writes the parts of a Matroska stream that ffmpeg reads from a pipe:
/// raw RGBA video (`V_UNCOMPRESSED`, colour space `RGBA`) and, when
/// asked, 16-bit little-endian PCM (`A_PCM/INT/LIT`). Times are in
/// microseconds. Every block gets a cluster of its own, so each carries
/// its absolute time and tracks may interleave in any order.
abstract final class Matroska() {
  /// Number of the video track.
  static const videoTrack = 1;

  /// Number of the audio track.
  static const audioTrack = 2;

  /// The EBML header, segment start, info and tracks.
  static Uint8List header({
    required int width,
    required int height,
    ({int sampleRate, int channels})? audio,
  }) {
    final out = BytesBuilder(copy: false)
      ..add(
        _element(0x1A45DFA3, [
          ..._uint(0x4286, 1), // EBMLVersion
          ..._uint(0x42F7, 1), // EBMLReadVersion
          ..._uint(0x42F2, 4), // EBMLMaxIDLength
          ..._uint(0x42F3, 8), // EBMLMaxSizeLength
          ..._string(0x4282, 'matroska'), // DocType
          ..._uint(0x4287, 4), // DocTypeVersion
          ..._uint(0x4285, 2), // DocTypeReadVersion
        ]),
      )
      // Segment of unknown size: the stream ends when the pipe closes.
      ..add(const [0x18, 0x53, 0x80, 0x67, 0x01, 0xFF, 0xFF, 0xFF])
      ..add(const [0xFF, 0xFF, 0xFF, 0xFF])
      ..add(
        _element(0x1549A966, [
          ..._uint(0x2AD7B1, 1000), // TimestampScale: 1 µs
          ..._string(0x4D80, 'video_encoder_plus'), // MuxingApp
          ..._string(0x5741, 'video_encoder_plus'), // WritingApp
        ]),
      );
    final video = _element(0xAE, [
      ..._uint(0xD7, videoTrack), // TrackNumber
      ..._uint(0x73C5, videoTrack), // TrackUID
      ..._uint(0x83, 1), // TrackType: video
      ..._string(0x86, 'V_UNCOMPRESSED'), // CodecID
      ..._element(0xE0, [
        ..._uint(0xB0, width), // PixelWidth
        ..._uint(0xBA, height), // PixelHeight
        ..._element(0x2EB524, 'RGBA'.codeUnits), // ColourSpace
      ]),
    ]);
    final sound = audio == null
        ? const <int>[]
        : _element(0xAE, [
            ..._uint(0xD7, audioTrack),
            ..._uint(0x73C5, audioTrack),
            ..._uint(0x83, 2), // TrackType: audio
            ..._string(0x86, 'A_PCM/INT/LIT'),
            ..._element(0xE1, [
              ..._element(
                0xB5, // SamplingFrequency
                (ByteData(8)..setFloat64(0, audio.sampleRate.toDouble())).buffer
                    .asUint8List(),
              ),
              ..._uint(0x9F, audio.channels), // Channels
              ..._uint(0x6264, 16), // BitDepth
            ]),
          ]);
    out.add(_element(0x1654AE6B, [...video, ...sound]));
    return out.takeBytes();
  }

  /// A cluster holding one frame of [track] at [timeUs]. With
  /// [durationUs] the frame lasts exactly that long (used for the last
  /// video frame); otherwise until the next one.
  static Uint8List block({
    required int track,
    required int timeUs,
    required Uint8List data,
    int? durationUs,
  }) {
    final out = BytesBuilder(copy: false);
    blockParts(
      track: track,
      timeUs: timeUs,
      data: data,
      durationUs: durationUs,
    ).forEach(out.add);
    return out.takeBytes();
  }

  /// [block] as the bytes before [data], [data] itself, and the bytes
  /// after it, so a large frame can be written without being copied.
  static List<Uint8List> blockParts({
    required int track,
    required int timeUs,
    required Uint8List data,
    int? durationUs,
  }) {
    // Track number, 16-bit time relative to the cluster (0), flags.
    final head = [0x80 | track, 0, 0, if (durationUs == null) 0x80 else 0];
    final frameSize = head.length + data.length;
    // SimpleBlock (keyframe), or a BlockGroup: Block + BlockDuration.
    final blockId = durationUs == null ? 0xA3 : 0xA1;
    final frameHead = [...encodeId(blockId), ...encodeSize(frameSize), ...head];
    final after = durationUs == null ? const <int>[] : _uint(0x9B, durationUs);
    final List<int> before;
    final int bodySize;
    if (durationUs == null) {
      before = frameHead;
      bodySize = frameHead.length + data.length;
    } else {
      final groupSize = frameHead.length + data.length + after.length;
      before = [...encodeId(0xA0), ...encodeSize(groupSize), ...frameHead];
      bodySize = before.length + data.length + after.length;
    }
    final time = _uint(0xE7, timeUs); // Cluster timestamp
    return [
      Uint8List.fromList([
        ...encodeId(0x1F43B675),
        ...encodeSize(time.length + bodySize),
        ...time,
        ...before,
      ]),
      data,
      Uint8List.fromList(after),
    ];
  }

  static List<int> _element(int id, List<int> payload) => [
    ...encodeId(id),
    ...encodeSize(payload.length),
    ...payload,
  ];

  /// An unsigned integer element, big-endian in as few bytes as needed.
  static List<int> uintElement(int id, int value) => _uint(id, value);

  static List<int> _uint(int id, int value) {
    final bytes = <int>[];
    var v = value;
    do {
      bytes.insert(0, v & 0xFF);
      v >>= 8;
    } while (v > 0);
    return _element(id, bytes);
  }

  static List<int> _string(int id, String value) =>
      _element(id, value.codeUnits);

  /// An EBML element ID, as its bytes.
  static List<int> encodeId(int id) => [
    for (var shift = (id.bitLength - 1) ~/ 8 * 8; shift >= 0; shift -= 8)
      (id >> shift) & 0xFF,
  ];

  /// An EBML variable-size integer: the length marker, then the value.
  /// All-ones values are reserved (unknown size), so they take a byte
  /// more.
  static List<int> encodeSize(int value) {
    var length = 1;
    while (value >= (1 << (7 * length)) - 1) {
      length++;
    }
    final bytes = List<int>.filled(length, 0);
    var v = value;
    for (var i = length - 1; i >= 0; i--) {
      bytes[i] = v & 0xFF;
      v >>= 8;
    }
    bytes[0] |= 1 << (8 - length);
    return bytes;
  }
}
