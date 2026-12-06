// Opens a native encoder in the folder given second, adds a frame, then
// cancels it (`cancel`) or leaves it open (`abandon`), and prints
// `ready`. Run by lifetime_test.
import 'dart:io';
import 'dart:typed_data';

import 'package:video_encoder_plus/video_encoder_plus.dart';

Future<void> main(List<String> args) async {
  final encoder = await VideoEncoder.open(
    path: '${args[1]}/abandoned.mp4',
    config: const EncoderConfig(width: 64, height: 48),
    backend: .native,
  );
  await encoder.addFrame(Uint8List(64 * 48 * 4), at: Duration.zero);
  if (args.first == 'cancel') await encoder.cancel();
  stdout.writeln('ready');
}
