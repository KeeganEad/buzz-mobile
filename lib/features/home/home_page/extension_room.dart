part of '../home_page.dart';

/// The chat toolbar actions the open Duo rail keeps room for, below its own
/// buttons and above the tabs.
const _railChatActions = 3;
// Profile is above the detail actions. Compose follows the tab group.
const _railControls = 1;

/// How many extension destinations get a button in a tab bar [width] wide,
/// beside New, while every tab keeps a full touch target.
int _barExtensionRoom(double width, double composeGap) {
  final spare =
      width -
      floatingRowHeight -
      composeGap -
      MessagesNavigationBar.minStretchedWidth;
  return math.max(0, (spare / (mobileTabBarHeight + Grid.xs)).floor());
}

/// How many extension destinations get a button on the Duo rail. A chat's
/// toolbar actions start a slot below each rail button, so each button stays
/// only while [_railChatActions] actions still fit above the tabs.
int _railExtensionRoom(BuildContext context, Size window, FoldStrip strip) {
  final anchor = duoRailAnchor(window, strip, IosNavigationMetrics.of(context));
  // The rail's bottom inset, as the workspace and the rail apply it.
  final bottomInset =
      math.max(
        strip.bottomClearance,
        MediaQuery.viewPaddingOf(context).bottom,
      ) +
      Grid.xs;
  final tabsTop =
      strip.rect.bottom -
      bottomInset -
      MessagesNavigationBar.railHeight -
      Grid.xs -
      MessagesNavigationBar.railWidth -
      anchor.dy;
  final slots =
      (tabsTop - duoToolbarActionsExtent(_railChatActions)) /
      duoToolbarSlotExtent;
  return math.max(0, slots.floor() - _railControls);
}

/// The community menu's entries for every extension destination, including
/// those without room for a button, which [open] opens.
List<({String label, String symbol, VoidCallback onPressed})>
_extensionMenuActions(
  List<HostedExtensionDestination> destinations,
  void Function(HostedExtensionDestination) open,
) => [
  for (final destination in destinations)
    (
      label: destination.destination.label,
      symbol: 'puzzlepiece',
      onPressed: () => open(destination),
    ),
];
