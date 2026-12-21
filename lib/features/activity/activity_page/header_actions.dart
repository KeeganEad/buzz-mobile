part of '../activity_page.dart';

class _ActivityMenuButton<T> extends StatelessWidget {
  const _ActivityMenuButton({
    required this.value,
    required this.options,
    required this.onChanged,
    required this.controlKey,
    required this.popoverKey,
    required this.semanticLabel,
    required this.active,
  });
  final T value;
  final Map<T, String> options;
  final ValueChanged<T> onChanged;
  final String controlKey, popoverKey, semanticLabel;
  final bool active;
  String get label => options[value]!;

  @override
  Widget build(BuildContext context) {
    if (defaultTargetPlatform == TargetPlatform.iOS) {
      final textScaler = MediaQuery.textScalerOf(context);
      final height = max(48.0, textScaler.scale(16) * 1.4 + 16);
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 4),
        child: IosMessageCreateButton(
          key: ValueKey(controlKey),
          label: label,
          labelFontSize: 16,
          icon: 'chevronDown',
          iconSize: Grid.menuChevronSize,
          showIconWithLabel: true,
          eagerGestures: false,
          accessibilityLabel: semanticLabel,
          width: nativeGlassChipWidth(context, label, menu: true),
          height: height - 8,
          plain: false,
          fillWidth: true,
          deferMenuActions: false,
          selectedIndex: options.keys.toList().indexOf(value),
          actions: [
            for (final entry in options.entries)
              (
                label: entry.value,
                symbol: '',
                onPressed: () => onChanged(entry.key),
              ),
          ],
        ),
      );
    }
    return Builder(
      builder: (buttonContext) => TextButton(
        key: ValueKey(controlKey),
        style: _activityFilterStyle(context, active),
        onPressed: () async {
          final selected = await showAnchoredPopoverContent<T>(
            context: buttonContext,
            width: 240,
            menuPadding: const EdgeInsets.all(appMenuInset),
            alignment: AnchoredPopoverAlignment.start,
            surfaceKey: ValueKey(popoverKey),
            items: [
              for (final entry in options.entries)
                if (defaultTargetPlatform == TargetPlatform.android)
                  Builder(
                    builder: (rowContext) => AppMenuRow(
                      label: entry.value,
                      selected: value == entry.key,
                      useSelectionCheckmark: true,
                      onTap: () => Navigator.of(rowContext).pop(entry.key),
                    ),
                  )
                else
                  CheckedPopupMenuItem(
                    value: entry.key,
                    checked: value == entry.key,
                    height: Grid.xl,
                    child: Text(entry.value),
                  ),
            ],
          );
          if (buttonContext.mounted && selected != null) onChanged(selected);
        },
        child: Semantics(
          label: semanticLabel,
          selected: active,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              const SizedBox(width: Grid.quarter),
              const Icon(BuzzIcons.chevronDown, size: Grid.menuChevronSize),
            ],
          ),
        ),
      ),
    );
  }
}

ButtonStyle _activityFilterStyle(BuildContext context, bool active) =>
    TextButton.styleFrom(
      minimumSize: Size(
        0,
        max(44.0, MediaQuery.textScalerOf(context).scale(16) * 1.4 + 12),
      ),
      padding: const EdgeInsets.symmetric(horizontal: 12),
      side: active ? BorderSide.none : context.navigationControlStroke,
      shape: const StadiumBorder(),
      textStyle: filterChipTextStyle.copyWith(
        leadingDistribution: TextLeadingDistribution.even,
      ),
      visualDensity: VisualDensity.standard,
      tapTargetSize: MaterialTapTargetSize.padded,
      foregroundColor: active
          ? context.colors.primary
          : context.colors.onSurface,
      backgroundColor: active
          ? context.colors.primaryContainer
          : context.controlSurface,
    );

const _senderOptions = {
  'Anyone': 'Anyone',
  'People': 'People',
  'Agents': 'Agents',
};

/// Keep UIKit controls below the scrim until the sheet has finished closing.
Future<T?> showInboxSheet<T>({
  required BuildContext context,
  required String title,
  required WidgetBuilder builder,
  SheetConfirmation<T>? confirmation,
  bool useMediumDetent = false,
}) async {
  final presenting = defaultTargetPlatform == TargetPlatform.iOS
      ? ModalRoute.of(context)
      : null;
  final release = presenting == null
      ? null
      : BottomUpPageRoute.retainControlsForSheet(presenting);
  ModalRoute<dynamic>? route;
  try {
    final result = await showBuzzModalBottomSheet<T>(
      context: context,
      title: title,
      confirmation: confirmation,
      useMediumDetent: useMediumDetent,
      showDragHandle: useMediumDetent,
      isScrollControlled: true,
      useSafeArea: true,
      nativeIosBarrier: presenting != null,
      builder: (sheet) {
        route = ModalRoute.of(sheet);
        return builder(sheet);
      },
    );
    // Start the title roll only once the sheet is out of the way.
    if (release != null || confirmation != null) await route?.completed;
    return result;
  } finally {
    release?.call();
  }
}

Future<void> showActivityFilters(
  BuildContext context,
  ValueNotifier<InboxFilter> type,
  ValueNotifier<String> sender,
  ValueNotifier<ActivitySort> view,
) async {
  const views = {
    ActivitySort.chronological: 'Chronological',
    ActivitySort.unreadFirst: 'Unread first',
  };
  const icons = {
    'Unread first': ('mail', BuzzIcons.mail),
    'Chronological': ('history', BuzzIcons.history),
    'All': ('bell', BuzzIcons.bell),
    'Threads': ('thread-spool', null),
    'Mentions': ('at', BuzzIcons.atSign),
    'DMs': ('message.circle', BuzzIcons.messageCircle),
    'Reminders': ('clock', BuzzIcons.clock),
    'Drafts': ('square.and.pencil', BuzzIcons.edit),
    'Anyone': ('person.2', BuzzIcons.users),
    'People': ('person', BuzzIcons.user),
    'Agents': ('agent', null),
  };
  if (defaultTargetPlatform == TargetPlatform.iOS) {
    const channel = MethodChannel('buzz/activity_filters');
    Map<String, String> row(String id, String label) => {
      'id': id,
      'label': label,
      'icon': icons[label]!.$1,
    };
    try {
      final sheetTheme = utilitySheetThemeData(Theme.of(context));
      final result = await channel.invokeMapMethod<String, String>('present', {
        'dark': sheetTheme.brightness == Brightness.dark,
        'pageBackgroundArgb': sheetTheme.colorScheme.surface.toARGB32(),
        'containerBackgroundArgb': sheetTheme
            .colorScheme
            .surfaceContainerHighest
            .toARGB32(),
        'type': type.value.name,
        'sender': sender.value,
        'view': view.value.name,
        'views': [for (final e in views.entries) row(e.key.name, e.value)],
        'types': [
          for (final e in _activityTypeOptions.entries)
            row(e.key.name, e.value),
        ],
        'senders': [
          for (final e in _senderOptions.entries) row(e.key, e.value),
        ],
      });
      if (!context.mounted || result == null) return;
      final next = _activityTypeOptions.keys
          .where((k) => k.name == result['type'])
          .firstOrNull;
      if (next != null && _senderOptions.containsKey(result['sender'])) {
        type.value = next;
        sender.value = result['sender'] as String;
        view.value =
            views.keys.where((v) => v.name == result['view']).firstOrNull ??
            view.value;
      }
      return;
    } on MissingPluginException {
      // Embedded engines without the native presenter use the shared sheet.
    } on PlatformException catch (error) {
      if (error.code != 'unavailable') rethrow;
    }
    if (!context.mounted) return;
  }
  final coverRail =
      isCompactDuoWindow(context) &&
      (DuoToolbarScope.maybeStripOf(context) ??
              FoldGeometry.of(context).strip) !=
          null;
  final pendingType = ValueNotifier(type.value);
  final pendingSender = ValueNotifier(sender.value);
  final pendingView = ValueNotifier(view.value);
  try {
    final apply = await showInboxSheet<bool>(
      confirmation: (
        label: 'Apply filters',
        result: true,
        changes: Listenable.merge([pendingType, pendingSender, pendingView]),
        visible: () =>
            pendingType.value != type.value ||
            pendingSender.value != sender.value ||
            pendingView.value != view.value,
      ),
      context: context,
      title: 'Activity filters',
      useMediumDetent: coverRail,
      builder: (sheet) {
        Widget choices<T>(
          String title,
          Map<T, String> options,
          T choice,
          ValueChanged<T> select,
        ) => SheetActionSection(
          label: title,
          children: [
            for (final entry in options.entries)
              Semantics(
                selected: choice == entry.key,
                child: ListTile(
                  key: ValueKey('activity-choice-${entry.value}'),
                  iconColor: sheet.colors.onSurface,
                  leading: switch (entry.value) {
                    'Threads' => _threadSpool(sheet, 24),
                    'Agents' => const AgentNavigationIcon(),
                    _ => Icon(icons[entry.value]!.$2),
                  },
                  title: Text(entry.value),
                  trailing: choice == entry.key
                      ? const Icon(BuzzIcons.check)
                      : null,
                  onTap: () => select(entry.key),
                ),
              ),
          ],
        );
        return SingleChildScrollView(
          primary: coverRail ? true : null,
          physics: coverRail ? const AlwaysScrollableScrollPhysics() : null,
          padding: const EdgeInsets.fromLTRB(
            Grid.gutter,
            Grid.xxs,
            Grid.gutter,
            Grid.xs,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (pendingType.value != InboxFilter.reminders &&
                  pendingType.value != InboxFilter.drafts) ...[
                choices(
                  'Sort by',
                  views,
                  pendingView.value,
                  (value) => pendingView.value = value,
                ),
                const SizedBox(height: Grid.sm),
              ],
              choices(
                'What to show',
                _activityTypeOptions,
                pendingType.value,
                (value) => pendingType.value = value,
              ),
              if (pendingType.value != InboxFilter.reminders &&
                  pendingType.value != InboxFilter.drafts) ...[
                const SizedBox(height: Grid.sm),
                choices(
                  'From',
                  _senderOptions,
                  pendingSender.value,
                  (value) => pendingSender.value = value,
                ),
              ],
            ],
          ),
        );
      },
    );
    if (apply == true && context.mounted) {
      type.value = pendingType.value;
      sender.value = pendingSender.value;
      view.value = pendingView.value;
    }
  } finally {
    pendingType.dispose();
    pendingSender.dispose();
    pendingView.dispose();
  }
}

EdgeInsets _activityScrollPadding(
  BuildContext context, {
  double horizontal = 0,
  double top = Grid.xxs,
  double bottom = Grid.xxs,
}) => EdgeInsets.fromLTRB(
  horizontal,
  top,
  horizontal,
  MediaQuery.paddingOf(context).bottom + bottom,
);

/// Conversation-oriented Activity inbox.
///
/// Matches desktop's Home inbox item design and semantics (see
/// `desktop/src/features/home/ui/InboxListPane.tsx`): full sender avatar +
/// name, destination chip, time,
/// message preview — while keeping mobile's list → canonical destination
/// navigation. Row taps deep-link to the represented message (oldest unread
/// for grouped conversations) rather than just opening the channel.
const _activityTypeOptions = {
  InboxFilter.all: 'All',
  InboxFilter.thread: 'Threads',
  InboxFilter.mention: 'Mentions',
  InboxFilter.dm: 'DMs',
  InboxFilter.reminders: 'Reminders',
  InboxFilter.drafts: 'Drafts',
};

enum ActivitySort { chronological, unreadFirst }

// Roll in the order the choices appear in the sheet, including sender changes.
({String text, int order}) activityFilterTitle(
  InboxFilter type,
  String sender,
) {
  final order =
      _activityTypeOptions.keys.toList().indexOf(type) * _senderOptions.length;
  final label = _activityTypeOptions[type]!;
  if (type == InboxFilter.drafts || type == InboxFilter.reminders) {
    return (text: label, order: order);
  }
  final base = type == InboxFilter.all ? 'All Activity' : label;
  return (
    text: sender == 'Anyone' ? base : '$base · $sender',
    order: order + _senderOptions.keys.toList().indexOf(sender),
  );
}

/// Snapshot only the openers that can move between these two filters.
/// Participation itself is mutable, so compare membership by value.
@immutable
class _JoinedOpeners {
  const _JoinedOpeners(this.ids);
  final Set<String> ids;

  @override
  bool operator ==(Object other) =>
      other is _JoinedOpeners && setEquals(ids, other.ids);

  @override
  int get hashCode => Object.hashAllUnordered(ids);
}
