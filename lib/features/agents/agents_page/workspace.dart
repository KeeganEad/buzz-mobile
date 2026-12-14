part of '../agents_page.dart';

/// The tab header's Add agent control, matching the header's other buttons.
class _AddAgentButton extends StatelessWidget implements NavigationGroupable {
  const _AddAgentButton({required this.onPressed});

  /// Null while the account or another creation is busy.
  final VoidCallback? onPressed;

  NavigationIconButton get _button => NavigationIconButton(
    icon: IosGlassNavigationIcon.plus,
    materialIcon: BuzzIcons.plus,
    semanticLabel: 'Add agent',
    onPressed: onPressed,
  );

  // Joins Search beside it in one pill.
  @override
  NavigationGroupItem get groupItem => _button.groupItem;

  @override
  Widget build(BuildContext context) => _button;
}

class _AgentsWorkspace extends StatelessWidget {
  const _AgentsWorkspace({required this.child});
  final Widget child;

  @override
  Widget build(BuildContext context) =>
      defaultTargetPlatform != TargetPlatform.iOS
      ? child
      : AdaptiveConversationDestination(
          emptyLabel: 'Select an agent',
          preferredListWidth:
              (DuoToolbarScope.maybeOf(context)?.strip ??
                      FoldGeometry.of(context).strip) !=
                  null
              ? 375
              : null,
          listWidthFraction:
              (DuoToolbarScope.maybeOf(context)?.strip ??
                      FoldGeometry.of(context).strip) !=
                  null
              ? null
              : .5,
          child: child,
        );
}
