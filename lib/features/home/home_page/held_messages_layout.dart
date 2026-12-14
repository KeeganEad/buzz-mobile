part of '../home_page.dart';

/// Messages' page, which keeps its split width and rail insets while hidden
/// behind expanded Home instead of laying out again at the window's.
class _HeldMessagesLayout extends StatelessWidget {
  const _HeldMessagesLayout({
    required this.layout,
    required this.hold,
    required this.active,
    required this.child,
  });

  /// The width, media width and rail insets Messages last laid out with.
  final ObjectRef<(double, double, EdgeInsets)?> layout;

  /// Whether Messages is hidden behind expanded Home, so keeps [layout].
  final bool hold;

  /// Whether Messages owns the rail's controls and Back.
  final bool active;

  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final media = MediaQuery.sizeOf(context).width;
      final pane = DuoToolbarScope.maybeOf(context);
      final insets = pane?.contentInsets ?? EdgeInsets.zero;
      if (!hold) layout.value = (constraints.maxWidth, media, insets);
      final (width, mediaWidth, heldInsets) =
          layout.value ?? (constraints.maxWidth, media, insets);
      return OverflowBox(
        alignment: Alignment.centerLeft,
        minWidth: width,
        maxWidth: width,
        child: MediaQueryOverride(
          transform: (media) =>
              media.copyWith(size: Size(mediaWidth, media.size.height)),
          child: pane == null
              ? child
              : DuoToolbarScope(
                  strip: pane.strip,
                  // Hidden behind another tab, Messages owns no controls or
                  // Back.
                  active: pane.active && active,
                  showsAdjacentConversation: pane.showsAdjacentConversation,
                  besideConversation: pane.besideConversation,
                  contentInsets: heldInsets,
                  leadingSlots: pane.leadingSlots,
                  child: child,
                ),
        ),
      );
    },
  );
}
