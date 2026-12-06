import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:args/args.dart';
import 'package:video_encoder_plus/src/config.dart';
import 'package:video_encoder_plus/src/encoder.dart';
import 'package:video_encoder_plus/src/image_loader.dart';

/// Exit code of a wrong command line.
const exitUsage = 64;

/// Exit code of an encoding that failed.
const exitFailure = 1;

/// Exit code when interrupted (Ctrl-C): the partial file is deleted.
const exitInterrupted = 130;

const _imageExtensions = {
  '.png', '.jpg', '.jpeg', '.webp', '.heic', '.heif', //
  '.gif', '.bmp', '.tif', '.tiff',
};

/// The options of `video_encoder_plus`.
ArgParser cliParser() => ArgParser()
  ..addOption('output', abbr: 'o', help: 'Video file to write.')
  ..addOption(
    'manifest',
    help:
        'JSON list of {"file": path, "duration": seconds}; paths are '
        'relative to the manifest. Each picture is shown for its duration.',
  )
  ..addOption(
    'images',
    help:
        'A folder, or a pattern like "frames/*.png": one picture per '
        'frame at --fps, in name order (zero-pad the numbers: frame002.png '
        'comes before frame010.png, frame2.png after frame10.png).',
  )
  ..addFlag(
    'raw',
    negatable: false,
    help:
        'Read raw RGBA frames from stdin (needs --size), one per frame '
        'at --fps.',
  )
  ..addOption(
    'size',
    help:
        'Video size, WIDTHxHEIGHT. Pictures are scaled to cover it, '
        "centred and cropped. Default: the first picture's size.",
  )
  ..addOption('fps', defaultsTo: '30', help: 'Frames per second.')
  ..addOption(
    'duration',
    help:
        'Length of the video in seconds; the last frame is held until '
        'then. Default: when the last frame ends.',
  )
  ..addOption('codec', allowed: ['h264', 'hevc'], defaultsTo: 'h264')
  ..addOption(
    'profile',
    allowed: ['baseline', 'main', 'high'],
    help: 'Default: high for H.264, main for HEVC.',
  )
  ..addOption(
    'bitrate',
    defaultsTo: '4M',
    help: 'Bits per second, e.g. 4000000, 800k or 8M.',
  )
  ..addOption(
    'keyframe-interval',
    defaultsTo: '2',
    help: 'Longest time between keyframes, in seconds.',
  )
  ..addOption('color', allowed: ['bt709', 'bt601'], defaultsTo: 'bt709')
  ..addOption(
    'audio',
    help: 'A file whose audio track goes into the video, cut at its end.',
  )
  ..addOption(
    'backend',
    allowed: ['auto', 'native', 'ffmpeg'],
    defaultsTo: 'auto',
    help:
        'native: the platform encoder (macOS); ffmpeg: a system ffmpeg '
        '(VIDEO_ENCODER_PLUS_FFMPEG, else the one on the PATH).',
  )
  ..addFlag('quiet', abbr: 'q', negatable: false, help: 'No progress.')
  ..addFlag('help', abbr: 'h', negatable: false, help: 'This help.');

/// Usage text, for `--help` and command-line errors.
String cliUsage() =>
    'Encodes pictures, or raw RGBA frames, to an H.264 or HEVC video.\n\n'
    'Usage:\n'
    '  video_encoder_plus --manifest slides.json -o out.mp4\n'
    '  video_encoder_plus --images "frames/*.png" --fps 30 -o out.mp4\n'
    '  producer | video_encoder_plus --raw --size 1080x1920 -o out.mp4\n\n'
    '${cliParser().usage}';

/// A frame to encode: the picture comes from a file or from stdin.
typedef _Frame = ({Duration at, String? file});

/// Runs the command line [arguments]; returns the exit code. Progress
/// and errors go to [log]; raw frames come from [input].
Future<int> runCli(
  List<String> arguments, {
  Stream<List<int>>? input,
  StringSink? log,
}) async {
  final out = log ?? stderr;
  final ArgResults options;
  try {
    options = cliParser().parse(arguments);
  } on FormatException catch (error) {
    out.writeln('error: ${error.message}\n\n${cliUsage()}');
    return exitUsage;
  }
  if (options.flag('help')) {
    out.writeln(cliUsage());
    return 0;
  }
  try {
    return await _run(options, input ?? stdin, out);
  } on _UsageError catch (error) {
    out.writeln('error: ${error.message}\n\nSee --help.');
    return exitUsage;
  } on VideoEncoderException catch (error) {
    out.writeln('error (${error.code.name}): ${error.message}');
    return exitFailure;
  } on Exception catch (error) {
    // Files that cannot be read or written, a closed stdin, and the like.
    out.writeln('error: $error');
    return exitFailure;
  }
}

final class const _UsageError(final String message) implements Exception {
  /// Creates a [_UsageError].
  this;
}

Future<int> _run(
  ArgResults options,
  Stream<List<int>> input,
  StringSink out,
) async {
  final output =
      options.option('output') ??
      (throw const _UsageError('--output is missing'));
  final sources = [
    for (final name in ['manifest', 'images'])
      if (options.option(name) != null) name,
    if (options.flag('raw')) 'raw',
  ];
  if (sources.length != 1) {
    throw const _UsageError('give one of --manifest, --images or --raw');
  }
  final fps = _positiveInt(options.option('fps')!, 'fps');
  final backend = EncoderBackend.values.byName(options.option('backend')!);
  var size = switch (options.option('size')) {
    final text? => _size(text),
    null => null,
  };
  final codec = VideoCodec.values.byName(options.option('codec')!);

  // The timeline: when each picture starts, and when the video ends.
  final List<_Frame>? frames;
  Duration? end;
  switch (sources.single) {
    case 'manifest':
      (frames, end) = _manifest(options.option('manifest')!);
    case 'images':
      final files = _images(options.option('images')!);
      frames = [
        for (var i = 0; i < files.length; i++)
          (at: _frameTime(i, fps), file: files[i]),
      ];
      end = _frameTime(files.length, fps);
    default:
      if (size == null) throw const _UsageError('--raw needs --size');
      frames = null;
  }
  if (options.option('duration') case final text?) {
    end = _seconds(text, 'duration');
    if (frames != null && end <= frames.last.at) {
      throw _UsageError(
        '--duration must be after the last picture starts '
        '(${_secondsText(frames.last.at)} s)',
      );
    }
  }

  // Without --size, the first picture sets it (rounded down to even).
  DecodedImage? first;
  if (size == null) {
    first = await ImageLoader.load(frames!.first.file!, backend: backend);
    size = (width: first.width & ~1, height: first.height & ~1);
    if (size.width == 0 || size.height == 0) {
      throw _UsageError('${frames.first.file} is too small');
    }
    if (size.width != first.width || size.height != first.height) {
      first = null; // load it again at the even size
    }
  }

  final config = EncoderConfig(
    width: size.width,
    height: size.height,
    codec: codec,
    profile: switch (options.option('profile')) {
      final name? => VideoProfile.values.byName(name),
      null => codec == .hevc ? .main : .high,
    },
    bitrate: _bitrate(options.option('bitrate')!),
    keyframeInterval: _seconds(
      options.option('keyframe-interval')!,
      'keyframe-interval',
    ),
    color: VideoColorSpace.values.byName(options.option('color')!),
    container: output.toLowerCase().endsWith('.mov') ? .mov : .mp4,
    frameRate: fps,
  );
  if (config.problems case [final problem, ...]) throw _UsageError(problem);

  final encoder = await VideoEncoder.open(
    path: output,
    config: config,
    audioFile: options.option('audio'),
    backend: backend,
  );
  var interrupted = false;
  final interrupt = ProcessSignal.sigint.watch().listen((_) {
    interrupted = true;
  });
  final quiet = options.flag('quiet');
  final terminal = out == stderr && stderr.hasTerminal;
  void progress(int done, int? total) {
    if (quiet || !terminal) return;
    stderr.write('\rframe $done${total == null ? '' : '/$total'}');
  }

  try {
    var count = 0;
    if (frames != null) {
      for (final (index, frame) in frames.indexed) {
        if (interrupted) break;
        final picture = index == 0 && first != null
            ? first
            : await ImageLoader.load(
                frame.file!,
                width: size.width,
                height: size.height,
                backend: backend,
              );
        await encoder.addFrame(picture.rgba, at: frame.at);
        progress(++count, frames.length);
      }
    } else {
      await for (final rgba in _rawFrames(
        input,
        size.width * size.height * 4,
      )) {
        if (interrupted) break;
        await encoder.addFrame(rgba, at: _frameTime(count, fps));
        progress(++count, null);
      }
      final lastAt = _frameTime(count - 1, fps);
      if (count > 0 && end != null && end <= lastAt) {
        await encoder.cancel();
        throw _UsageError(
          '--duration must be after the last frame starts '
          '(${_secondsText(lastAt)} s)',
        );
      }
      end ??= _frameTime(count, fps);
    }
    if (terminal && !quiet) stderr.writeln();
    if (interrupted) {
      await encoder.cancel();
      out.writeln('interrupted: $output deleted');
      return exitInterrupted;
    }
    if (count == 0) {
      await encoder.cancel();
      throw const _UsageError('no frames');
    }
    await encoder.finish(end: end);
    if (!quiet) {
      out.writeln(
        'wrote $output: ${size.width}x${size.height}, $count frames, '
        '${_secondsText(end!)} s',
      );
    }
    return 0;
  } on Object {
    await encoder.cancel();
    // In a terminal Ctrl-C reaches ffmpeg too, which may die first.
    if (interrupted) {
      out.writeln('interrupted: $output deleted');
      return exitInterrupted;
    }
    rethrow;
  } finally {
    await interrupt.cancel();
  }
}

String _secondsText(Duration time) =>
    (time.inMicroseconds / 1e6).toStringAsFixed(2);

Duration _frameTime(int index, int fps) =>
    Duration(microseconds: index * Duration.microsecondsPerSecond ~/ fps);

int _positiveInt(String text, String name) {
  final value = int.tryParse(text);
  if (value == null || value <= 0) {
    throw _UsageError('--$name must be a positive whole number');
  }
  return value;
}

Duration _seconds(String text, String name) {
  final value = double.tryParse(text);
  if (value == null || value <= 0) {
    throw _UsageError('--$name must be a positive number of seconds');
  }
  return Duration(microseconds: (value * 1e6).round());
}

({int width, int height}) _size(String text) {
  final match = RegExp(r'^(\d+)x(\d+)$').firstMatch(text);
  if (match == null) throw const _UsageError('--size must be WIDTHxHEIGHT');
  return (
    width: int.parse(match.group(1)!),
    height: int.parse(match.group(2)!),
  );
}

int _bitrate(String text) {
  final match = RegExp(r'^(\d+(?:\.\d+)?)([kKmM]?)$').firstMatch(text);
  if (match == null) {
    throw const _UsageError('--bitrate must look like 4000000, 800k or 8M');
  }
  final scale = switch (match.group(2)!.toLowerCase()) {
    'k' => 1000,
    'm' => 1000000,
    _ => 1,
  };
  return (double.parse(match.group(1)!) * scale).round();
}

(List<_Frame>, Duration) _manifest(String path) {
  final file = File(path);
  final Object? json;
  try {
    json = jsonDecode(file.readAsStringSync());
  } on FileSystemException catch (error) {
    throw _UsageError('cannot read $path: ${error.message}');
  } on FormatException catch (error) {
    throw _UsageError('$path is not JSON: ${error.message}');
  }
  if (json is! List || json.isEmpty) {
    throw _UsageError('$path must be a non-empty JSON list');
  }
  final folder = file.parent.path;
  final frames = <_Frame>[];
  var at = Duration.zero;
  for (final (index, entry) in json.indexed) {
    if (entry case {'file': final String name, 'duration': final num seconds}
        when seconds > 0) {
      final picture = File(name).isAbsolute ? name : '$folder/$name';
      frames.add((at: at, file: picture));
      at += Duration(microseconds: (seconds * 1e6).round());
    } else {
      throw _UsageError(
        '$path[$index] must be {"file": path, "duration": seconds > 0}',
      );
    }
  }
  return (frames, at);
}

// A folder (its pictures), or a folder and a name pattern with * and ?.
List<String> _images(String spec) {
  final Directory folder;
  final bool Function(String name) matches;
  if (Directory(spec).existsSync()) {
    folder = Directory(spec);
    matches = (name) {
      final dot = name.lastIndexOf('.');
      return dot >= 0 &&
          _imageExtensions.contains(name.substring(dot).toLowerCase());
    };
  } else {
    final file = File(spec);
    folder = file.parent;
    final glob = RegExp.escape(file.uri.pathSegments.last)
        .replaceAll(r'\*', '.*')
        .replaceAll(r'\?', '.');
    final pattern = RegExp('^$glob\$');
    matches = pattern.hasMatch;
  }
  if (!folder.existsSync()) throw _UsageError('no folder ${folder.path}');
  final files = [
    for (final entity in folder.listSync())
      if (entity is File && matches(entity.uri.pathSegments.last)) entity.path,
  ]..sort();
  if (files.isEmpty) throw _UsageError('no pictures match $spec');
  return files;
}

// Cuts the input into frames of exactly frameBytes; a partial last one
// is an error.
Stream<Uint8List> _rawFrames(Stream<List<int>> input, int frameBytes) async* {
  var frame = Uint8List(frameBytes);
  var filled = 0;
  await for (final chunk in input) {
    var offset = 0;
    while (offset < chunk.length) {
      final n = (chunk.length - offset).clamp(0, frameBytes - filled);
      frame.setRange(filled, filled + n, chunk, offset);
      filled += n;
      offset += n;
      if (filled == frameBytes) {
        yield frame;
        frame = Uint8List(frameBytes);
        filled = 0;
      }
    }
  }
  if (filled != 0) {
    throw _UsageError(
      'stdin ended inside a frame ($filled of $frameBytes bytes)',
    );
  }
}
