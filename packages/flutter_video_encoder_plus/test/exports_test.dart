import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';

void main() {
  test('re-exports the encoder settings', () {
    expect(const EncoderConfig(width: 2, height: 2).problems, isEmpty);
  });
}
