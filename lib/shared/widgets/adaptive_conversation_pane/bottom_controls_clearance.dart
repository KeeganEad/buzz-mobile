part of '../adaptive_conversation_pane.dart';

/// A thread or other conversation pushed over the selected one. It keeps
/// controls drawn over the pane, such as a phone tab bar, and their room.
class ConversationPageRoute<T> extends MaterialPageRoute<T> {
  ConversationPageRoute({required super.builder, super.settings});

  @override
  Widget buildContent(BuildContext context) =>
      _ClearsBottomControls(child: super.buildContent(context));
}

class _BottomControlsClearance extends InheritedWidget {
  const _BottomControlsClearance({
    required this.clearance,
    required super.child,
  });

  final double clearance;

  @override
  bool updateShouldNotify(_BottomControlsClearance oldWidget) =>
      clearance != oldWidget.clearance;
}

/// Treats the pane's bottom controls as bottom safe area: a composer rests
/// above them and the keyboard slides over them.
class _ClearsBottomControls extends StatelessWidget {
  const _ClearsBottomControls({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final clearance =
        context
            .dependOnInheritedWidgetOfExactType<_BottomControlsClearance>()
            ?.clearance ??
        0;
    // One wrapper at every clearance, so crossing the phone/wide breakpoint
    // doesn't remount the conversation.
    // A pane another tab hides keeps its conversation, which holds the
    // keyboard insets so keyboard motion elsewhere doesn't rebuild it.
    return CoveredRouteKeyboardInsets(
      isCovered: !ConversationPaneScope.isShownOf(context),
      child: MediaQueryOverride(
        transform: (media) {
          if (clearance == 0) return media;
          final bottom = math.max(media.viewPadding.bottom, clearance);
          return media.copyWith(
            viewPadding: media.viewPadding.copyWith(bottom: bottom),
            padding: media.padding.copyWith(
              bottom: math.max(0, bottom - media.viewInsets.bottom),
            ),
          );
        },
        child: child,
      ),
    );
  }
}
