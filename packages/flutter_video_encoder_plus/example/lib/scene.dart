import 'dart:math' as math;

import 'package:flutter/widgets.dart';

/// Benchmark frame at time [t] (0..1): a dark card with a glowing,
/// spinning medal, drifting particles, a counting number and a progress
/// track. Roughly the paint load of a share card.
class const BenchmarkScene({
  /// Time of the frame, 0..1.
  required final double t,

  /// Logical size of the card.
  required final Size size,
  super.key,
}) extends StatelessWidget {
  /// Creates a [BenchmarkScene].
  this;

  @override
  Widget build(BuildContext context) => Directionality(
    textDirection: .ltr,
    child: DefaultTextStyle(
      style: const TextStyle(color: Color(0xFFFFFFFF), fontSize: 16),
      child: DecoratedBox(
        decoration: const BoxDecoration(
          gradient: LinearGradient(
            begin: .topLeft,
            end: .bottomRight,
            colors: [Color(0xFF101828), Color(0xFF1D2939), Color(0xFF0B1220)],
          ),
        ),
        child: Stack(
          children: [
            Positioned.fill(child: CustomPaint(painter: _Particles(t))),
            Align(
              alignment: const Alignment(0, -.35),
              child: Transform.rotate(
                angle: t * 4 * math.pi,
                child: Container(
                  width: size.width * .5,
                  height: size.width * .5,
                  decoration: BoxDecoration(
                    shape: .circle,
                    gradient: const SweepGradient(
                      colors: [
                        Color(0xFFFEC84B),
                        Color(0xFFF79009),
                        Color(0xFFFEDF89),
                        Color(0xFFFEC84B),
                      ],
                    ),
                    boxShadow: [
                      BoxShadow(
                        color: const Color(0xFFFEC84B).withValues(alpha: .5),
                        blurRadius: 40 + 20 * math.sin(t * 8),
                        spreadRadius: 4,
                      ),
                    ],
                  ),
                ),
              ),
            ),
            Align(
              alignment: const Alignment(0, .45),
              child: Column(
                mainAxisSize: .min,
                children: [
                  Text(
                    '${(t * 1250).round()} m',
                    style: const TextStyle(
                      fontSize: 56,
                      fontWeight: .w800,
                      letterSpacing: -1,
                    ),
                  ),
                  const SizedBox(height: 8),
                  const Text('Goal reached: climbed this month'),
                  const SizedBox(height: 24),
                  SizedBox(
                    width: size.width * .7,
                    height: 8,
                    child: ClipRRect(
                      borderRadius: const .all(.circular(4)),
                      child: Stack(
                        children: [
                          const Positioned.fill(
                            child: ColoredBox(color: Color(0x33FFFFFF)),
                          ),
                          FractionallySizedBox(
                            widthFactor: t,
                            child: const ColoredBox(color: Color(0xFFFEC84B)),
                          ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    ),
  );
}

class _Particles(final double t) extends CustomPainter {
  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint();
    final random = math.Random(7);
    for (var i = 0; i < 120; i++) {
      final x = random.nextDouble() * size.width;
      final y =
          (random.nextDouble() * size.height - t * 200 * (1 + i % 3)) %
          size.height;
      paint.color = Color.fromARGB(40 + random.nextInt(120), 255, 220, 140);
      canvas.drawCircle(Offset(x, y), 1 + random.nextDouble() * 3, paint);
    }
  }

  @override
  bool shouldRepaint(_Particles old) => old.t != t;
}
