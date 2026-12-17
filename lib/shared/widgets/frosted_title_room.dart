part of 'frosted_app_bar.dart';

/// The room a centered title has between the bar's leading control and its
/// actions, which the layout delegate measures before it lays out the title.
///
/// The title may use whatever room the leading and actions leave free. It
/// stays centered whenever it fits between equal side margins, and slides
/// toward the narrower side only when centering would clip it, so a long or
/// large-text title isn't cut short by an uneven header. A title that fills
/// the room it's given keeps the equal margins, so it stays centered as well
/// (see [_TitleFit]).
@immutable
class _TitleRoom {
  const _TitleRoom({
    required this.rowStart,
    required this.width,
    required this.height,
    required this.left,
    required this.right,
    required this.actionsWidth,
    required this.centerOffset,
    required this.controlsBottom,
  });

  /// Where the title row starts in the bar's content, past its inset.
  final double rowStart;

  /// The title row's size.
  final double width;
  final double height;

  /// The leading control's width and the gap after it, if there is one.
  final double left;

  /// The actions' width and the gap before them, if there are any.
  final double right;
  final double actionsWidth;
  final double centerOffset;

  /// How far below the row's top its controls reach.
  final double controlsBottom;

  /// The width between the leading control and the actions.
  double get freeWidth => max(0.0, width - left - right);

  /// The width between equal side margins.
  double get symmetricWidth => max(0.0, width - 2 * max(left, right));

  /// Where a title [titleWidth] wide starts in the title row.
  double titleX(double titleWidth) {
    final centeredX =
        (width - titleWidth) / 2 +
        min(
          centerOffset,
          max(0.0, (width - titleWidth) / 2 - actionsWidth - Grid.xs),
        );
    return centeredX.clamp(left, max(left, width - right - titleWidth));
  }

  @override
  bool operator ==(Object other) =>
      other is _TitleRoom &&
      other.rowStart == rowStart &&
      other.width == width &&
      other.height == height &&
      other.left == left &&
      other.right == right &&
      other.actionsWidth == actionsWidth &&
      other.centerOffset == centerOffset &&
      other.controlsBottom == controlsBottom;

  @override
  int get hashCode => Object.hash(
    rowStart,
    width,
    height,
    left,
    right,
    actionsWidth,
    centerOffset,
    controlsBottom,
  );
}

/// Constraints that also carry the title row's room, so a title laid out
/// with them lays out again whenever the room changes, even at the same
/// size, such as when the bar's controls change width.
class _TitleRoomConstraints extends BoxConstraints {
  const _TitleRoomConstraints(
    this.room, {
    super.maxWidth,
    super.minWidth,
    super.maxHeight,
  });

  final _TitleRoom room;

  @override
  bool operator ==(Object other) =>
      super == other && other is _TitleRoomConstraints && other.room == room;

  @override
  int get hashCode => Object.hash(super.hashCode, room);
}

/// A bar's large title, collapsing into its centered title as [progress]
/// goes from 0 to 1, for [FrostedAppBar.collapsingTitle].
///
/// At rest it sits at the bar's gutter in a band [restHeight] tall right
/// below the toolbar row. As it rises toward the row, the room it may use
/// eases from the gutters to the room between the row's leading control and
/// actions, reaching it just as the title reaches the row's controls, so it
/// keeps clear of them without a jump. At 1 it ends exactly where the bar
/// places its centered title.
///
/// While the title is too wide for that room it scales down to fit rather
/// than being cut short, but never below [minScale], so a title still larger
/// than the bar's own keeps its whole word as the room narrows. Pass the
/// ratio of the bar's title size to the title's current size, so it shrinks
/// no further than the bar's title and hands over to it without a jump.
class FrostedCollapsingTitle extends SingleChildRenderObjectWidget {
  const FrostedCollapsingTitle({
    super.key,
    required this.progress,
    required this.restHeight,
    this.minScale = 1,
    required super.child,
  });

  final double progress;
  final double restHeight;
  final double minScale;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderCollapsingTitle(
        progress: progress,
        restHeight: restHeight,
        minScale: minScale,
      );

  @override
  void updateRenderObject(BuildContext context, RenderObject renderObject) {
    (renderObject as _RenderCollapsingTitle)
      ..progress = progress
      ..restHeight = restHeight
      ..minScale = minScale;
  }
}

/// Lays out across the bar's full width from the toolbar row's top, given
/// the row's room by the bar's layout (see [_TitleRoomConstraints]).
class _RenderCollapsingTitle extends RenderShiftedBox {
  _RenderCollapsingTitle({
    required double progress,
    required double restHeight,
    required double minScale,
  }) : _progress = progress,
       _restHeight = restHeight,
       _minScale = minScale,
       super(null);

  double _progress;
  set progress(double value) {
    if (value == _progress) return;
    _progress = value;
    markNeedsLayout();
  }

  double _restHeight;
  set restHeight(double value) {
    if (value == _restHeight) return;
    _restHeight = value;
    markNeedsLayout();
  }

  double _minScale;
  set minScale(double value) {
    if (value == _minScale) return;
    _minScale = value;
    markNeedsLayout();
  }

  /// How much the title is scaled down to fit its room, 1 when it fits.
  double _scale = 1;

  @override
  void performLayout() {
    final room = (constraints as _TitleRoomConstraints).room;
    final toolbarHeight = room.height;
    // The band the title moves through: right below the row at rest, the
    // row itself once collapsed.
    final bandTop = toolbarHeight * (1 - _progress);
    final bandHeight =
        _restHeight * (1 - _progress) + toolbarHeight * _progress;
    size = constraints.constrain(
      Size(constraints.maxWidth, bandTop + bandHeight),
    );
    final child = this.child;
    if (child == null) return;
    final restStart = Grid.gutter;
    final restEnd = max(restStart, size.width - Grid.gutter);
    final natural = child.getMaxIntrinsicWidth(double.infinity);
    // Lays the title out in the room between start and end, scaled down to
    // fit it if it's wider, as far as minScale allows.
    void fit(double start, double end) {
      final space = max(0.0, end - start);
      final floor = _minScale.clamp(precisionErrorTolerance, 1.0).toDouble();
      _scale = natural > space && natural > 0
          ? (space / natural).clamp(floor, 1.0).toDouble()
          : 1.0;
      child.layout(
        BoxConstraints(
          maxWidth: space / _scale,
          maxHeight: bandHeight / _scale,
        ),
        parentUsesSize: true,
      );
    }

    fit(restStart, restEnd);
    double titleTop() =>
        bandTop + (bandHeight - child.size.height * _scale) / 2;
    // How far the title has risen toward the row's controls: 0 at rest,
    // where its top sits half its band's slack below the row, and 1 once it
    // reaches the controls' bottom edge.
    final restTop =
        toolbarHeight + (_restHeight - child.size.height * _scale) / 2;
    final approach = restTop - room.controlsBottom;
    final reach = approach > precisionErrorTolerance
        ? (1 - (titleTop() - room.controlsBottom) / approach)
              .clamp(0.0, 1.0)
              .toDouble()
        : titleTop() < room.controlsBottom - precisionErrorTolerance
        ? 1.0
        : 0.0;
    double ease(double from, double to) => from + (to - from) * reach;
    final start = ease(restStart, room.rowStart + room.left);
    final end = max(
      start,
      ease(restEnd, room.rowStart + room.width - room.right),
    );
    if (reach > 0) fit(start, end);
    final width = child.size.width * _scale;
    final collapsedX = room.rowStart + room.titleX(width);
    final x = (restStart + (collapsedX - restStart) * _progress)
        .clamp(start, max(start, end - width))
        .toDouble();
    (child.parentData! as BoxParentData).offset = Offset(x, titleTop());
  }

  Matrix4 get _transform => Matrix4.diagonal3Values(_scale, _scale, 1);

  @override
  void paint(PaintingContext context, Offset offset) {
    final child = this.child;
    if (child == null) return;
    final childOffset = (child.parentData! as BoxParentData).offset;
    if (_scale == 1) {
      layer = null;
      context.paintChild(child, offset + childOffset);
      return;
    }
    layer = context.pushTransform(
      needsCompositing,
      offset + childOffset,
      _transform,
      (context, offset) => context.paintChild(child, offset),
      oldLayer: layer is TransformLayer ? layer! as TransformLayer : null,
    );
  }

  @override
  void applyPaintTransform(RenderBox child, Matrix4 transform) {
    super.applyPaintTransform(child, transform);
    transform.multiply(_transform);
  }

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) {
    final child = this.child;
    if (child == null) return false;
    final childOffset = (child.parentData! as BoxParentData).offset;
    return result.addWithPaintTransform(
      transform: Matrix4.translationValues(childOffset.dx, childOffset.dy, 0)
        ..multiply(_transform),
      position: position,
      hitTest: (result, position) => child.hitTest(result, position: position),
    );
  }
}

/// Lays out a centered title in all the room it's offered, and again between
/// equal side margins if it fills that room.
///
/// A title sized to its content that only fits in the extra room keeps it, so
/// it can slide aside rather than be cut short. One that fills its room, such
/// as a conversation title that centers its own content, keeps the equal
/// margins so its center stays the bar's. Plain text titles skip this, since
/// text fills its room only when it's too long for it.
class _TitleFit extends SingleChildRenderObjectWidget {
  const _TitleFit({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) => _RenderTitleFit();
}

class _RenderTitleFit extends RenderProxyBox {
  @override
  void performLayout() {
    final child = this.child;
    if (child == null) {
      size = constraints.smallest;
      return;
    }
    final outer = constraints;
    final inner = BoxConstraints(
      minWidth: outer.minWidth,
      maxWidth: outer.maxWidth,
      minHeight: outer.minHeight,
      maxHeight: outer.maxHeight,
    );
    child.layout(inner, parentUsesSize: true);
    final symmetric = outer is _TitleRoomConstraints
        ? outer.room.symmetricWidth
        : double.infinity;
    if (symmetric < outer.maxWidth &&
        child.size.width >= outer.maxWidth - precisionErrorTolerance) {
      child.layout(
        inner.copyWith(
          minWidth: min(outer.minWidth, symmetric),
          maxWidth: symmetric,
        ),
        parentUsesSize: true,
      );
    }
    size = outer.constrain(child.size);
  }
}

IosNavigationAction? _nativeAction(Widget? widget) {
  if (widget is Padding) return _nativeAction(widget.child);
  if (widget is SizedBox) return _nativeAction(widget.child);
  if (widget is IosGlassNavigationAction) {
    return IosNavigationAction(
      label: widget.label,
      onPressed: widget.isBusy ? null : widget.onPressed,
    );
  }
  if (widget is IosGlassNavigationButton) {
    final symbol = switch (widget.icon) {
      IosGlassNavigationIcon.plus => 'plus',
      IosGlassNavigationIcon.send => 'arrow.up',
      IosGlassNavigationIcon.microphone => 'mic',
      IosGlassNavigationIcon.more => 'ellipsis',
      IosGlassNavigationIcon.bell => 'bell',
      IosGlassNavigationIcon.search => 'magnifyingglass',
      IosGlassNavigationIcon.filter => 'line.3.horizontal.decrease',
      IosGlassNavigationIcon.trash => 'trash',
      IosGlassNavigationIcon.reply => 'arrowshape.turn.up.left',
      IosGlassNavigationIcon.back => 'chevron.backward',
      IosGlassNavigationIcon.close => 'xmark',
      IosGlassNavigationIcon.check => 'checkmark',
      IosGlassNavigationIcon.camera => 'camera',
      IosGlassNavigationIcon.photoLibrary => 'photo.on.rectangle',
      IosGlassNavigationIcon.palette => 'paintpalette',
      IosGlassNavigationIcon.droplet => 'drop',
      IosGlassNavigationIcon.emoji => 'face.smiling',
      IosGlassNavigationIcon.person => 'person',
      IosGlassNavigationIcon.frame => 'crop',
      IosGlassNavigationIcon.rotateCamera =>
        'arrow.triangle.2.circlepath.camera',
      IosGlassNavigationIcon.shutter => 'circle',
      IosGlassNavigationIcon.colorSwatch => 'circle.fill',
      IosGlassNavigationIcon.sun => 'sun.max',
      IosGlassNavigationIcon.moon => 'moon',
      IosGlassNavigationIcon.systemAppearance => 'circle.lefthalf.filled',
    };
    return IosNavigationAction(
      label: widget.label ?? widget.semanticLabel,
      symbol: widget.label == null ? symbol : null,
      selected: widget.isSelected,
      onPressed: widget.isBusy ? null : widget.onPressed,
    );
  }
  if (widget is IconButton) {
    final icon = widget.icon is Icon ? (widget.icon as Icon).icon : null;
    final symbol = icon == BuzzIcons.x
        ? 'xmark'
        : icon == BuzzIcons.chevronLeft || icon == BuzzIcons.arrowLeft
        ? 'chevron.backward'
        : icon == BuzzIcons.users
        ? 'person.2'
        : 'ellipsis';
    return IosNavigationAction(
      label: widget.tooltip ?? 'Action',
      symbol: symbol,
      onPressed: widget.onPressed,
    );
  }
  if (widget is ButtonStyleButton && widget.child is Text) {
    return IosNavigationAction(
      label: (widget.child as Text).data ?? '',
      onPressed: widget.onPressed,
    );
  }
  return null;
}
