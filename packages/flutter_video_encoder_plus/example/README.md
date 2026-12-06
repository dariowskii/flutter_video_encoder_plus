# Example

Render a widget animated over time to an MP4:

```dart
import 'package:flutter/widgets.dart';
import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';

/// A card that slides in and fills a progress bar over 3 seconds.
Widget card(Duration t) {
  final p = (t.inMilliseconds / 3000).clamp(0.0, 1.0);
  return ColoredBox(
    color: const Color(0xFF101820),
    child: Center(
      child: Transform.translate(
        offset: Offset(0, 40 * (1 - p)),
        child: Container(
          width: 280,
          height: 120,
          padding: const EdgeInsets.all(20),
          color: const Color(0xFFFFFFFF),
          child: Align(
            alignment: Alignment.bottomLeft,
            child: FractionallySizedBox(
              widthFactor: p,
              child: Container(height: 8, color: const Color(0xFFFF8A3D)),
            ),
          ),
        ),
      ),
    ),
  );
}

Future<String> export(BuildContext context, String path) =>
    WidgetVideo.render(
      path: path,
      size: const Size(360, 640),
      pixelRatio: 3, // 1080 × 1920
      duration: const Duration(seconds: 3),
      fps: 30,
      wrap: OffscreenRenderer.wrapFrom(context, pixelRatio: 3),
      builder: card,
    );
```

The app in this folder is the package's benchmark and smoke test. It
times each stage of turning a widget into video on the device it runs
on, and `--dart-define=SMOKE=true` writes the smoke-test files instead
(see [CONTRIBUTING](../../../CONTRIBUTING.md)).
