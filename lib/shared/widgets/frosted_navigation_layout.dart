part of 'frosted_app_bar.dart';

/// The key a header control keeps in the native bar and in its Flutter
/// stand-in, one per [slot] of the bar whose suppression is [value].
class _SlotKey extends GlobalObjectKey {
  const _SlotKey(this.slot, super.value);

  final String slot;

  @override
  bool operator ==(Object other) =>
      other is _SlotKey && other.slot == slot && identical(other.value, value);

  @override
  int get hashCode => Object.hash(slot, identityHashCode(value));
}

enum _NavigationSlot { leading, title, actions, collapsingTitle }

class _CenteredNavigationLayout extends StatelessWidget {
  const _CenteredNavigationLayout({
    this.leading,
    this.title,
    this.actions,
    required this.centered,
    this.centerOffset = 0,
    this.topAlignedActions = false,
    this.titleIsText = false,
    this.rowStart = 0,
    this.rowEndInset = 0,
    this.collapsingTitle,
  });

  final Widget? leading;
  final Widget? title;
  final Widget? actions;
  final bool centered;
  final double centerOffset;
  final bool topAlignedActions;
  final bool titleIsText;

  /// The row's insets in the bar, for [collapsingTitle], which spans it.
  final double rowStart;
  final double rowEndInset;
  final FrostedCollapsingTitle? collapsingTitle;

  @override
  Widget build(BuildContext context) {
    if (!centered) {
      return Row(
        children: [
          ?leading,
          if (title != null) Expanded(child: title!) else const Spacer(),
          ?actions,
        ],
      );
    }
    return CustomMultiChildLayout(
      delegate: _CenteredNavigationLayoutDelegate(
        topAlignedActions,
        centerOffset,
        rowStart,
        rowEndInset,
      ),
      children: [
        if (leading != null)
          LayoutId(id: _NavigationSlot.leading, child: leading!),
        if (title != null)
          LayoutId(
            id: _NavigationSlot.title,
            child: titleIsText ? title! : _TitleFit(child: title!),
          ),
        if (actions != null)
          LayoutId(id: _NavigationSlot.actions, child: actions!),
        if (collapsingTitle != null)
          LayoutId(
            id: _NavigationSlot.collapsingTitle,
            child: collapsingTitle!,
          ),
      ],
    );
  }
}

class _CenteredNavigationLayoutDelegate extends MultiChildLayoutDelegate {
  _CenteredNavigationLayoutDelegate(
    this.topAlignedActions,
    this.centerOffset,
    this.rowStart,
    this.rowEndInset,
  );
  final double centerOffset;
  final bool topAlignedActions;
  final double rowStart;
  final double rowEndInset;
  @override
  void performLayout(Size size) {
    Size leadingSize = Size.zero;
    var controlsBottom = 0.0;
    if (hasChild(_NavigationSlot.leading)) {
      leadingSize = layoutChild(
        _NavigationSlot.leading,
        BoxConstraints.loose(size),
      );
      final top = topAlignedActions
          ? Grid.xxs
          : (size.height - leadingSize.height) / 2;
      positionChild(_NavigationSlot.leading, Offset(0, top));
      controlsBottom = top + leadingSize.height;
    }

    Size actionsSize = Size.zero;
    if (hasChild(_NavigationSlot.actions)) {
      actionsSize = layoutChild(
        _NavigationSlot.actions,
        BoxConstraints.loose(size),
      );
      final top = topAlignedActions
          ? Grid.xxs
          : (size.height - actionsSize.height) / 2;
      positionChild(
        _NavigationSlot.actions,
        Offset(size.width - actionsSize.width, top),
      );
      controlsBottom = max(controlsBottom, top + actionsSize.height);
    }

    // The titles get the room with their constraints, so they lay out again
    // whenever it changes.
    final room = _TitleRoom(
      rowStart: rowStart,
      width: size.width,
      height: size.height,
      left: leadingSize.width == 0 ? 0.0 : leadingSize.width + Grid.xs,
      right: actionsSize.width == 0 ? 0.0 : actionsSize.width + Grid.xs,
      actionsWidth: actionsSize.width,
      centerOffset: centerOffset,
      controlsBottom: controlsBottom,
    );
    if (hasChild(_NavigationSlot.title)) {
      final titleSize = layoutChild(
        _NavigationSlot.title,
        _TitleRoomConstraints(
          room,
          maxWidth: room.freeWidth,
          maxHeight: size.height,
        ),
      );
      positionChild(
        _NavigationSlot.title,
        Offset(
          room.titleX(titleSize.width),
          (size.height - titleSize.height) / 2,
        ),
      );
    }
    if (hasChild(_NavigationSlot.collapsingTitle)) {
      // Spans the whole bar from the row's top, and draws past the row into
      // the bar's bottom extension.
      final barWidth = rowStart + size.width + rowEndInset;
      layoutChild(
        _NavigationSlot.collapsingTitle,
        _TitleRoomConstraints(room, minWidth: barWidth, maxWidth: barWidth),
      );
      positionChild(_NavigationSlot.collapsingTitle, Offset(-rowStart, 0));
    }
  }

  @override
  bool shouldRelayout(
    covariant _CenteredNavigationLayoutDelegate oldDelegate,
  ) =>
      topAlignedActions != oldDelegate.topAlignedActions ||
      centerOffset != oldDelegate.centerOffset ||
      rowStart != oldDelegate.rowStart ||
      rowEndInset != oldDelegate.rowEndInset;
}
