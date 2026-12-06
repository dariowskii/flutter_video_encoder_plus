import 'dart:math' as math;

import 'package:flutter/widgets.dart';
import 'package:flutter_video_encoder_plus/flutter_video_encoder_plus.dart';
import 'package:video_encoder_benchmark/scene.dart';

/// Renders one part of [BenchmarkScene] off screen at launch, as
/// WidgetVideo does (`--dart-define=CRASH=<variant>`). Reading a picture
/// back before the app's first frame was rasterised crashed Impeller's
/// OpenGL ES backend on Android; OffscreenRenderer now waits for it.
Future<String> renderVariant(String variant, {int frames = 30}) async {
  const size = Size(360, 640);
  final renderer = OffscreenRenderer(size: size, pixelRatio: 3);
  try {
    for (var i = 0; i < frames; i++) {
      final t = i / (frames - 1);
      final image = await renderer.render(_variant(variant, t, size));
      final data = await image.toByteData();
      image.dispose();
      if (data == null) return 'no bytes';
    }
    return 'ok';
  } finally {
    renderer.dispose();
  }
}

Widget _variant(String variant, double t, Size size) {
  Widget circle(BoxDecoration decoration) => Center(
    child: Container(
      width: size.width * .5,
      height: size.width * .5,
      decoration: decoration,
    ),
  );
  const sweep = SweepGradient(
    colors: [Color(0xFFFEC84B), Color(0xFFF79009), Color(0xFFFEC84B)],
  );
  final shadow = BoxShadow(
    color: const Color(0xFFFEC84B).withValues(alpha: .5),
    blurRadius: 40 + 20 * math.sin(t * 8),
    spreadRadius: 4,
  );
  return switch (variant) {
    'full' => BenchmarkScene(t: t, size: size),
    'plain' => const ColoredBox(color: Color(0xFF336699)),
    'linear' => const DecoratedBox(
      decoration: BoxDecoration(
        gradient: LinearGradient(
          colors: [Color(0xFF101828), Color(0xFF0B1220)],
        ),
      ),
    ),
    'sweep' => circle(const BoxDecoration(shape: .circle, gradient: sweep)),
    'shadow' => circle(
      BoxDecoration(
        shape: .circle,
        color: const Color(0xFFFEC84B),
        boxShadow: [shadow],
      ),
    ),
    'shadow_rect' => circle(
      BoxDecoration(color: const Color(0xFFFEC84B), boxShadow: [shadow]),
    ),
    'clip' => const Center(
      child: SizedBox(
        width: 200,
        height: 8,
        child: ClipRRect(
          borderRadius: .all(.circular(4)),
          child: ColoredBox(color: Color(0xFFFEC84B)),
        ),
      ),
    ),
    'text' => const Directionality(
      textDirection: .ltr,
      child: Center(child: Text('1250 m', style: TextStyle(fontSize: 56))),
    ),
    _ => throw ArgumentError.value(variant, 'variant'),
  };
}
