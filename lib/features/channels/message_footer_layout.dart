import 'dart:math' as math;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

import '../../shared/widgets/reduce_motion.dart';

/// Places reactions at the bottom edge of a message.
/// Both children remain inside the hit-test bounds, including overlapping badges.
class MessageFooterLayout extends StatelessWidget {
  /// Creates a message with overlapping reaction controls.
  const MessageFooterLayout({
    super.key,
    required this.child,
    required this.footer,
    this.trailing,
    this.footerEndPadding = 0,
    this.overlap = 0,
    this.animateSize = false,
  });

  /// Main message content.
  final Widget child;

  /// Controls attached to the bottom of the message.
  final Widget footer;

  /// Optional right-aligned action below the body, beside or below reactions.
  final Widget? trailing;

  /// Empty space at the right edge of the reaction footer.
  final double footerEndPadding;

  /// Vertical distance shared by the message and its controls.
  final double overlap;

  /// Smoothly adjusts the space occupied by added or removed reactions.
  final bool animateSize;

  @override
  Widget build(BuildContext context) {
    final layout = _FooterLayout(
      overlap: overlap,
      footerEndPadding: footerEndPadding,
      children: [child, footer, ?trailing],
    );
    if (!animateSize || reduceMotionOf(context)) return layout;
    return AnimatedSize(
      duration: const Duration(milliseconds: 200),
      curve: Curves.easeInOutCubic,
      alignment: Alignment.topLeft,
      clipBehavior: Clip.none,
      child: layout,
    );
  }
}

class _FooterLayout extends MultiChildRenderObjectWidget {
  const _FooterLayout({
    required this.overlap,
    required this.footerEndPadding,
    required super.children,
  });
  final double overlap;
  final double footerEndPadding;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderMessageFooter(overlap, footerEndPadding);

  @override
  void updateRenderObject(
    BuildContext context,
    covariant RenderBox renderObject,
  ) {
    (renderObject as _RenderMessageFooter)
      ..overlap = overlap
      ..footerEndPadding = footerEndPadding;
  }
}

class _RenderMessageFooter extends RenderBox
    with
        ContainerRenderObjectMixin<
          RenderBox,
          ContainerBoxParentData<RenderBox>
        >,
        RenderBoxContainerDefaultsMixin<
          RenderBox,
          ContainerBoxParentData<RenderBox>
        > {
  _RenderMessageFooter(this._overlap, this._footerEndPadding);

  double _footerEndPadding;
  set footerEndPadding(double value) {
    if (_footerEndPadding == value) return;
    _footerEndPadding = value;
    markNeedsLayout();
  }

  double _overlap;
  double get overlap => _overlap;
  set overlap(double value) {
    if (_overlap == value) return;
    _overlap = value;
    markNeedsLayout();
  }

  @override
  void setupParentData(RenderBox child) {
    if (child.parentData is! ContainerBoxParentData<RenderBox>) {
      child.parentData = _FooterParentData();
    }
  }

  Size _layout(BoxConstraints constraints, {required bool dry}) {
    final content = firstChild!;
    final footer = childAfter(content)!;
    final trailing = childAfter(footer);
    final loose = constraints.loosen();
    Size measure(RenderBox child) {
      if (dry) return child.getDryLayout(loose);
      child.layout(loose, parentUsesSize: true);
      return child.size;
    }

    final contentSize = measure(content);
    final footerSize = measure(footer);
    final trailingSize = trailing == null ? Size.zero : measure(trailing);
    final width = math.max(
      math.max(contentSize.width, footerSize.width),
      trailingSize.width,
    );
    final footerOffset = Offset(0, math.max(0, contentSize.height - overlap));
    final footerBottom = math.max(
      contentSize.height,
      footerOffset.dy + footerSize.height,
    );
    final trailingX = width - trailingSize.width;
    final fitsBeside = trailingX >= footerSize.width - _footerEndPadding;
    final trailingY = fitsBeside ? contentSize.height : footerBottom;
    if (!dry) {
      if (trailing != null) {
        (trailing.parentData! as ContainerBoxParentData<RenderBox>).offset =
            Offset(trailingX, trailingY);
      }
      (content.parentData! as ContainerBoxParentData<RenderBox>).offset =
          trailing == null ? Offset.zero : Offset(width - contentSize.width, 0);
      (footer.parentData! as ContainerBoxParentData<RenderBox>).offset =
          footerOffset;
    }
    return constraints.constrain(
      Size(width, math.max(footerBottom, trailingY + trailingSize.height)),
    );
  }

  @override
  Size computeDryLayout(BoxConstraints constraints) =>
      _layout(constraints, dry: true);

  @override
  void performLayout() => size = _layout(constraints, dry: false);

  @override
  void paint(PaintingContext context, Offset offset) =>
      defaultPaint(context, offset);

  @override
  bool hitTestChildren(BoxHitTestResult result, {required Offset position}) =>
      defaultHitTestChildren(result, position: position);
}

class _FooterParentData extends ContainerBoxParentData<RenderBox> {}
