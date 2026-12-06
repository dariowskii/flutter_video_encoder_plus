import 'package:video_encoder_plus/src/encoder.dart';
import 'package:video_encoder_plus/src/native/bindings.dart';

/// The [VideoEncoderErrorCode] a native result code stands for.
VideoEncoderErrorCode errorCodeOf(int code) => switch (code) {
  vepErrorArgument => .argument,
  vepErrorUnsupported => .unsupported,
  vepErrorState => .state,
  vepErrorIo => .io,
  _ => .encoder,
};
