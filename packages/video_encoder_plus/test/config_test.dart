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
  });
}
