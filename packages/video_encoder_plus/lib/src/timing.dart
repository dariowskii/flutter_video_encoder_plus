/// Ticks per second of every timestamp sent to an encoder, whatever the
/// frame rate: frames at 24, 25, 29.97, 30, 50, 60 and 120 fps land on
/// exact ticks (23.976 fps is within a quarter tick), and frames a few
/// microseconds apart stay apart.
const encoderTimescale = 90000;

/// [time] in [encoderTimescale] ticks, rounded to the nearest.
int ticksOf(Duration time) =>
    (time.inMicroseconds * encoderTimescale / Duration.microsecondsPerSecond)
        .round();
