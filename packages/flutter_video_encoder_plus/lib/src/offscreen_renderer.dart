import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Lays out and paints widgets in a render tree of its own, never shown
/// on screen, and reads them back as images.
///
/// The tree is not driven by vsync: each [paint] builds, lays out and
/// paints at once, so frames can be made as fast as the GPU reads them
/// back. Animations must therefore be functions of a time you pass in,
/// not of tickers. Pictures that load asynchronously (network or asset
/// images) must be loaded before, for example with `precacheImage`.
///
/// ```dart
/// final renderer = OffscreenRenderer(size: const Size(360, 640),
///     pixelRatio: 3);
/// final image = await renderer.render(const MyCard());
/// renderer.dispose();
/// ```
class OffscreenRenderer({
  /// Logical size of the picture.
  required final Size size,

  /// Image pixels per logical pixel.
  final double pixelRatio = 1,

  /// Wraps every widget before it is built, to give it what an app
  /// normally provides: theme, localizations, media query, text
  /// direction. Defaults to [defaultWrap]; see [wrapFrom] to copy them
  /// from a widget on screen.
  final Widget Function(Widget child)? wrap,
}) {
  /// Creates an [OffscreenRenderer].
  this;

  /// Width of the images made, in pixels.
  int get width => (size.width * pixelRatio).round();

  /// Height of the images made, in pixels.
  int get height => (size.height * pixelRatio).round();

  final _boundary = RenderRepaintBoundary();
  final _pipeline = PipelineOwner();
  final _build = BuildOwner(focusManager: FocusManager());
  RenderObjectToWidgetElement<RenderBox>? _root;
  RenderView? _view;

  /// Gives [child] a media query of [size] at [pixelRatio] and a
  /// left-to-right text direction: enough for widgets that need neither
  /// a theme nor localizations.
  Widget defaultWrap(Widget child) => MediaQuery(
    data: MediaQueryData(size: size, devicePixelRatio: pixelRatio),
    child: Directionality(textDirection: .ltr, child: child),
  );

  /// A [wrap] that gives off-screen widgets what [context] has: its
  /// inherited themes, localizations, text direction and media query,
  /// with the media query's pixel ratio set to [pixelRatio] (so widgets
  /// pick images for the export's resolution) and no system text
  /// scaling.
  ///
  /// Everything is read from [context] once, when this is called, so the
  /// returned function keeps working after [context] is unmounted. Call
  /// it while [context] is mounted.
  static Widget Function(Widget child) wrapFrom(
    BuildContext context, {
    required double pixelRatio,
  }) {
    final media = MediaQuery.of(context)
        .copyWith(devicePixelRatio: pixelRatio, textScaler: .noScaling);
    final direction = Directionality.of(context);
    final themes = InheritedTheme.capture(from: context, to: null);
    // Localizations.override reads the delegates of [context] when it is
    // called: call it once here and keep what it found.
    final localizations = Localizations.maybeLocaleOf(context) == null
        ? null
        : Localizations.override(context: context);
    return (child) {
      Widget tree = MediaQuery(
        data: media,
        child: Directionality(textDirection: direction, child: child),
      );
      if (localizations != null) {
        tree = Localizations(
          locale: localizations.locale,
          delegates: localizations.delegates,
          child: tree,
        );
      }
      return themes.wrap(tree);
    };
  }

  RenderPositionedBox? _frame;
  var _disposed = false;

  void _ensureView() {
    if (_view != null) return;
    final dispatcher = ui.PlatformDispatcher.instance;
    // The view only carries the configuration: nothing is shown in it.
    final flutterView =
        dispatcher.implicitView ??
        (dispatcher.views.isEmpty
            ? throw StateError('OffscreenRenderer needs a FlutterView.')
            : dispatcher.views.first);
    final frame = RenderPositionedBox(child: _boundary);
    final view = RenderView(
      view: flutterView,
      configuration: ViewConfiguration(
        logicalConstraints: BoxConstraints.tight(size),
        devicePixelRatio: pixelRatio,
      ),
      child: frame,
    );
    _pipeline.rootNode = view;
    view.prepareInitialFrame();
    _frame = frame;
    _view = view;
  }

  /// Builds, lays out and paints [widget], sized to [size]. The tree is
  /// kept between calls, so state and elements are reused when the next
  /// widget has the same shape.
  void paint(Widget widget) {
    _ensureView();
    final wrapped = (wrap ?? defaultWrap)(
      SizedBox.fromSize(size: size, child: widget),
    );
    _root = RenderObjectToWidgetAdapter<RenderBox>(
      container: _boundary,
      child: wrapped,
    ).attachToRenderTree(_build, _root);
    _build
      ..buildScope(_root!)
      ..finalizeTree();
    _pipeline
      ..flushLayout()
      ..flushCompositingBits()
      ..flushPaint();
  }

  /// Rasterises what [paint] painted last.
  ///
  /// Waits first, if needed, until the app has drawn its first frame:
  /// before that, Impeller's OpenGL ES backend (Android) has no GL
  /// context on the raster thread and reading a picture back crashes
  /// the app. An export started at launch therefore begins once the
  /// app is on screen.
  Future<ui.Image> toImage() async {
    await _firstFrame();
    return await _boundary.toImage(pixelRatio: pixelRatio);
  }

  /// Returns what [paint] painted last at once; the GPU rasterises it
  /// later, when the image is first used.
  ///
  /// Call it only once the app has drawn its first frame
  /// ([WidgetsBinding.firstFrameRasterized]); see [toImage].
  ui.Image toImageSync() => _boundary.toImageSync(pixelRatio: pixelRatio);

  // Completes once the app has rasterised its first frame. flutter test
  // never reports rasterised frames, and needs no wait.
  static Future<void> _firstFrame() async {
    final binding = WidgetsBinding.instance;
    if (binding.firstFrameRasterized) return;
    if (Platform.environment.containsKey('FLUTTER_TEST')) return;
    await binding.waitUntilFirstFrameRasterized;
  }

  /// Paints [widget] and rasterises it.
  Future<ui.Image> render(Widget widget) {
    paint(widget);
    return toImage();
  }

  /// Unmounts the tree and frees what the renderer holds; the renderer
  /// cannot be used after. Calling it again does nothing.
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (_root case final root?) {
      _root = RenderObjectToWidgetAdapter<RenderBox>(container: _boundary)
          .attachToRenderTree(_build, root);
      _build
        ..buildScope(_root!)
        ..finalizeTree();
      _root = null;
    }
    _pipeline.rootNode = null;
    _view?.dispose();
    _view = null;
    _frame?.dispose();
    _frame = null;
    _boundary.dispose();
    _pipeline.dispose();
    _build.focusManager.dispose();
  }
}
