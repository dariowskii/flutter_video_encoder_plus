import 'package:test/test.dart';
import 'package:video_encoder_plus/video_encoder_plus.dart';

void main() {
  group(EncoderConfig, () {
    test('defaults are usable', () {
      const config = EncoderConfig(width: 1080, height: 1920);
      expect(config.problems, isEmpty);
      expect(config.codec, VideoCodec.h264);
      expect(config.color, VideoColorSpace.bt709);
    });

    test('rejects odd sizes', () {
      const config = EncoderConfig(width: 1081, height: 1920);
      expect(config.problems, [contains('even')]);
    });

    test('rejects non-positive values', () {
      const config = EncoderConfig(
        width: 0,
        height: 1920,
        bitrate: 0,
        keyframeInterval: Duration.zero,
      );
      expect(config.problems, hasLength(3));
    });

    test('rejects values beyond the limits', () {
      expect(
        const EncoderConfig(
          width: EncoderConfig.maxDimension + 2,
          height: 2,
        ).problems,
        [contains('at most')],
      );
      expect(
        const EncoderConfig(
          width: 2,
          height: 2,
          bitrate: EncoderConfig.maxBitrate + 1,
        ).problems,
        [contains('bitrate')],
      );
      expect(
        const EncoderConfig(width: 2, height: 2, frameRate: 1001).problems,
        [contains('frameRate')],
      );
      expect(
        const EncoderConfig(
          width: 2,
          height: 2,
          keyframeInterval: Duration(microseconds: 999),
        ).problems,
        [contains('keyframeInterval')],
      );
      expect(
        const EncoderConfig(
          width: 2,
          height: 2,
          codec: .hevc,
          profile: .baseline,
        ).problems,
        [contains('baseline')],
      );
    });

    test('rejects audio the AAC encoder cannot take', () {
      const config = EncoderConfig(
        width: 2,
        height: 2,
        audio: AudioConfig(sampleRate: 45000, channels: 3, bitrate: 0),
      );
      expect(config.problems, hasLength(3));
      expect(AudioConfig.sampleRates, contains(48000));
    });

    test('compares by value', () {
      const a = EncoderConfig(width: 2, height: 2, audio: AudioConfig());
      const b = EncoderConfig(width: 2, height: 2, audio: AudioConfig());
      expect(a, b);
      expect(a.hashCode, b.hashCode);
      expect(a, isNot(a.copyWith(frameRate: 60)));
      expect(a.copyWith(clearAudio: true).audio, isNull);
      expect(a.copyWith().audio, a.audio);
      expect('$a', contains('2x2'));
    });
  });
}
