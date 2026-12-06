import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';

void main() {
  test('native library loads under flutter test', () {
    expect(NativeProbe.backend, 'apple');
  });
}
