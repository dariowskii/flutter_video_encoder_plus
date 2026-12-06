/// Ticks per second of every timestamp sent to an encoder, whatever the
/// frame rate: fine enough that frames at any common rate (23.976 to
/// 120 fps) land on exact ticks, and frames a few microseconds apart
/// stay apart.
const encoderTimescale = 90000;

/// [time] in [encoderTimescale] ticks, rounded to the nearest.
int ticksOf(Duration time) =>
    (time.inMicroseconds * encoderTimescale / Duration.microsecondsPerSecond)
        .round();
