import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// Lays out and paints a widget in its own render tree, never shown on
/// screen, so each stage of making a frame can be timed apart: [paint]
/// (build, layout, paint), then [toImage] or [toImageSync].
class OffscreenRenderer({
  /// Logical size of the picture.
  required final Size size,

  /// Exported pixels per logical pixel.
  required final double pixelRatio,
}) {
  /// Creates an [OffscreenRenderer].
  this;

  final _boundary = RenderRepaintBoundary();
  final _pipeline = PipelineOwner();
  final _build = BuildOwner(focusManager: FocusManager());
  RenderObjectToWidgetElement<RenderBox>? _root;
  RenderView? _view;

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

  /// Builds, lays out and paints [widget].
  void paint(Widget widget) {
    _ensureView();
    _root = RenderObjectToWidgetAdapter<RenderBox>(
      container: _boundary,
      child: SizedBox.fromSize(size: size, child: widget),
    ).attachToRenderTree(_build, _root);
    _build
      ..buildScope(_root!)
      ..finalizeTree();
    _pipeline
      ..flushLayout()
      ..flushCompositingBits()
      ..flushPaint();
  }

  /// Rasterises the last painted frame; completes when it is ready.
  Future<ui.Image> toImage() => _boundary.toImage(pixelRatio: pixelRatio);

  /// Returns the last painted frame at once, rasterised later on the GPU.
  ui.Image toImageSync() => _boundary.toImageSync(pixelRatio: pixelRatio);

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
