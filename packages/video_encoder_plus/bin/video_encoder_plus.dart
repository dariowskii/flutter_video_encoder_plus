import 'dart:io';

import 'package:video_encoder_plus/src/cli.dart';

Future<void> main(List<String> arguments) async {
  exitCode = await runCli(arguments);
}
