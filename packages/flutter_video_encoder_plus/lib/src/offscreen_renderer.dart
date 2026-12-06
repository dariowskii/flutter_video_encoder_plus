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
  /// scaling. Call it while [context] is mounted.
  static Widget Function(Widget child) wrapFrom(
    BuildContext context, {
    required double pixelRatio,
  }) {
    final media = MediaQuery.of(context)
        .copyWith(devicePixelRatio: pixelRatio, textScaler: .noScaling);
    final direction = Directionality.of(context);
    return (child) => InheritedTheme.captureAll(
      context,
      Localizations.override(
        context: context,
        child: MediaQuery(
          data: media,
          child: Directionality(textDirection: direction, child: child),
        ),
      ),
    );
  }

  void _ensureView() {
    if (_view != null) return;
    final view = RenderView(
      view: ui.PlatformDispatcher.instance.implicitView!,
      configuration: ViewConfiguration(
        logicalConstraints: BoxConstraints.tight(size),
        devicePixelRatio: pixelRatio,
      ),
      child: RenderPositionedBox(child: _boundary),
    );
    _pipeline.rootNode = view;
    view.prepareInitialFrame();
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
  Future<ui.Image> toImage() => _boundary.toImage(pixelRatio: pixelRatio);

  /// Returns what [paint] painted last at once; the GPU rasterises it
  /// later, when the image is first used.
  ui.Image toImageSync() => _boundary.toImageSync(pixelRatio: pixelRatio);

  /// Paints [widget] and rasterises it.
  Future<ui.Image> render(Widget widget) {
    paint(widget);
    return toImage();
  }

  /// Unmounts the tree; the renderer cannot be used after.
  void dispose() {
    if (_root case final root?) {
      _root = RenderObjectToWidgetAdapter<RenderBox>(container: _boundary)
          .attachToRenderTree(_build, root);
      _build
        ..buildScope(_root!)
        ..finalizeTree();
    }
    _pipeline.rootNode = null;
    _view?.dispose();
    _view = null;
  }
}
