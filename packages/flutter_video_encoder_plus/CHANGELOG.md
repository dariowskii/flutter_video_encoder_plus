## 0.1.0

First release.

* `WidgetVideo.render`: a widget that is a function of time, rendered
  off screen faster than real time and encoded to video, with audio,
  alpha, progress, cancellation and `isStatic` to skip unchanged
  frames.
* `OffscreenRenderer`: widgets to `ui.Image`s in a render tree of its
  own; `wrapFrom` gives it the app's theme, localizations and media
  query.
* Off-screen rendering waits for the app's first rasterised frame, so
  an export started at launch does not crash Impeller's OpenGL ES
  backend on Android.
* Re-exports `video_encoder_plus`.
