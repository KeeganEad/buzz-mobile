part of '../activity_page.dart';

/// Reminders surface for the Reminders filter — due/pending NIP-ER
/// reminders that deep-link to their target message.
class _RemindersList extends HookConsumerWidget {
  final void Function(Reminder reminder) onOpen;

  const _RemindersList({required this.onOpen});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    // Nothing else rebuilds an idle list as a reminder comes due.
    final clockNow = useMinuteClock();
    final remindersAsync = ref.watch(remindersProvider);
    final reminders = [
      for (final r in remindersAsync.value ?? const <Reminder>[])
        if (r.status == 'pending') r,
    ];

    if (remindersAsync.isLoading && reminders.isEmpty) {
      return const _FillSurface(
        child: Center(
          child: BuzzLoadingIndicator(
            size: 44,
            semanticLabel: 'Loading reminders',
          ),
        ),
      );
    }
    if (reminders.isEmpty) {
      return const _FillSurface(
        child: _EmptySurface(
          icon: Icon(BuzzIcons.clock),
          message: 'No reminders',
          detail: 'Reminders you set will show up here.',
        ),
      );
    }

    final now = clockNow.millisecondsSinceEpoch ~/ 1000;
    return SliverPadding(
      padding: _activityScrollPadding(context),
      sliver: SliverList.builder(
        itemCount: reminders.length,
        itemBuilder: (context, index) {
          final reminder = reminders[index];
          final due = reminder.isDue(now);
          final title = reminder.note?.trim().isNotEmpty == true
              ? reminder.note!.trim()
              : reminder.target?.preview ?? 'Reminder';
          return segmentedRow(
            context,
            index,
            reminders.length,
            _ActivityListItem(
              child: ListTile(
                key: ValueKey('reminder-row-${reminder.id}'),
                leading: Icon(
                  due ? BuzzIcons.bellRing : BuzzIcons.clock,
                  size: 20,
                  color: due
                      ? context.colors.primary
                      : context.colors.onSurfaceVariant,
                ),
                title: Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: reminder.notBefore != null
                    ? Text(
                        due
                            ? 'Due now'
                            : 'Due ${_inboxTimestamp(reminder.notBefore!, clockNow)}',
                      )
                    : null,
                onTap: () => onOpen(reminder),
              ),
            ),
            fill: _activityRowColor(context),
          );
        },
      ),
    );
  }
}

/// Drafts surface for the Drafts filter — locally saved unsent composer
/// text that reopens the target composer.
class _DraftsList extends ConsumerWidget {
  final List<ComposeDraft> drafts;
  final Map<String, Channel> channelById;
  final String? myPubkey;
  final void Function(ComposeDraft draft) onOpen;
  final void Function(ComposeDraft draft) onDelete;

  const _DraftsList({
    required this.drafts,
    required this.channelById,
    required this.myPubkey,
    required this.onOpen,
    required this.onDelete,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final names = ref.watch(identityNameSourcesProvider);
    if (drafts.isEmpty) {
      return const _FillSurface(
        child: _EmptySurface(
          icon: Icon(BuzzIcons.edit),
          message: 'No drafts',
          detail: 'Unsent messages you start composing will show up here.',
        ),
      );
    }

    return SliverPadding(
      padding: _activityScrollPadding(context),
      sliver: SliverList.builder(
        itemCount: drafts.length,
        itemBuilder: (context, index) {
          final draft = drafts[index];
          final channel = channelById[draft.channelId];
          final destination = channel == null
              ? 'Unavailable conversation'
              : channel.isDm
              ? resolveDmChannelDisplayLabel(
                  channel,
                  currentPubkey: myPubkey,
                  names: names,
                )
              : '#${channel.name}';
          return segmentedRow(
            context,
            index,
            drafts.length,
            _ActivityListItem(
              child: ListTile(
                key: ValueKey('draft-row-${draft.key}'),
                leading: Icon(
                  BuzzIcons.edit,
                  size: 20,
                  color: context.colors.onSurfaceVariant,
                ),
                title: Text(
                  draft.text.trim().isEmpty
                      ? (draft.attachments.length == 1
                            ? 'Attachment'
                            : '${draft.attachments.length} attachments')
                      : draft.text,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
                subtitle: Text(
                  draft.threadHeadId != null
                      ? 'Thread in $destination'
                      : destination,
                ),
                trailing: IconButton(
                  icon: const Icon(BuzzIcons.trash2, size: 18),
                  tooltip: 'Delete draft',
                  onPressed: () => onDelete(draft),
                ),
                onTap: () => onOpen(draft),
              ),
            ),
            fill: _activityRowColor(context),
          );
        },
      ),
    );
  }
}

/// Inbox list timestamp — desktop's `formatInboxTimestamp`:
/// time today, "Yesterday", short date this year, dated otherwise.
String _inboxTimestamp(int unixSeconds, DateTime current) {
  final date = DateTime.fromMillisecondsSinceEpoch(unixSeconds * 1000);
  final today = DateTime(current.year, current.month, current.day);
  final day = DateTime(date.year, date.month, date.day);
  final dayDiff = today.difference(day).inDays;

  if (dayDiff == 0) {
    final hour = date.hour % 12 == 0 ? 12 : date.hour % 12;
    final minute = date.minute.toString().padLeft(2, '0');
    return '$hour:$minute ${date.hour < 12 ? 'AM' : 'PM'}';
  }
  if (dayDiff == 1) return 'Yesterday';

  const months = [
    'Jan',
    'Feb',
    'Mar',
    'Apr',
    'May',
    'Jun',
    'Jul',
    'Aug',
    'Sep',
    'Oct',
    'Nov',
    'Dec',
  ];
  final label = '${months[date.month - 1]} ${date.day}';
  return date.year == current.year ? label : '$label, ${date.year}';
}

/// Drafts and reminders have no swipe action. Keep their drags local too.
class _ActivityListItem extends StatelessWidget {
  const _ActivityListItem({required this.child});
  final Widget child;
  @override
  Widget build(BuildContext context) => GestureDetector(
    excludeFromSemantics: true,
    behavior: HitTestBehavior.opaque,
    onHorizontalDragStart: (_) {},
    child: child,
  );
}
