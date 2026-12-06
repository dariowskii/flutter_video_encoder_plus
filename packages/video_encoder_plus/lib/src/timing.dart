import 'package:video_encoder_plus/src/encoder.dart';

/// Ticks per second of every timestamp sent to an encoder, whatever the
/// frame rate: frames at 24, 25, 29.97, 30, 50, 60 and 120 fps land on
/// exact ticks (23.976 fps is within a quarter tick), and frames a few
/// microseconds apart stay apart.
const encoderTimescale = 90000;

/// [time] in [encoderTimescale] ticks, rounded to the nearest.
int ticksOf(Duration time) =>
    (time.inMicroseconds * encoderTimescale / Duration.microsecondsPerSecond)
        .round();

/// Throws when [samples] more audio frames at [sampleRate], after
/// [given] already added, would end more than [VideoEncoder.maxAudioLead]
/// after [videoUs], the time of the last frame added (0 before any).
void checkAudioLead({
  required int given,
  required int samples,
  required int sampleRate,
  required int videoUs,
}) {
  final endUs =
      (given + samples) * Duration.microsecondsPerSecond ~/ sampleRate;
  final limitUs = videoUs + VideoEncoder.maxAudioLead.inMicroseconds;
  if (endUs > limitUs) {
    throw VideoEncoderException(
      .argument,
      'audio would reach ${Duration(microseconds: endUs)}, more than '
      '${VideoEncoder.maxAudioLead.inSeconds} s past the last frame '
      '(${Duration(microseconds: videoUs)}): add frames first',
    );
  }
}
