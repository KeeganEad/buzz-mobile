part of '../activity_page.dart';

/// The feed is newest first. Partition once without sorting each section.
List<({String? heading, InboxItem item, bool read})> _activitySections(
  List<InboxItem> items,
  bool Function(InboxItem) isDone,
  DateTime today, {
  bool Function(InboxItem)? keepInUnread,
}) {
  final result = <({String? heading, InboxItem item, bool read})>[];
  final read = <InboxItem>[];
  for (final item in items) {
    // Keep an opened unread in place while the adjacent chat reads it.
    // The swipe action still follows its actual read state.
    final done = isDone(item);
    if (done && !(keepInUnread?.call(item) ?? false)) {
      read.add(item);
      continue;
    }
    result.add((
      heading: result.isEmpty ? 'Unread' : null,
      item: item,
      read: done,
    ));
  }
  String? previous;
  final midnight = DateTime.utc(today.year, today.month, today.day);
  final labels = <DateTime, String>{};
  for (final item in read) {
    final date = DateTime.fromMillisecondsSinceEpoch(
      item.latestActivityAt * 1000,
    );
    // Compare calendar dates across daylight-saving boundaries.
    final day = DateTime.utc(date.year, date.month, date.day);
    final label = labels.putIfAbsent(day, () {
      final age = midnight.difference(day).inDays;
      if (age <= 0) return 'Today';
      if (age == 1) return 'Yesterday';
      if (age < 7) {
        return const [
          'Monday',
          'Tuesday',
          'Wednesday',
          'Thursday',
          'Friday',
          'Saturday',
          'Sunday',
        ][date.weekday - 1];
      }
      if (age < 14) return 'Last week';
      final month = const [
        'January',
        'February',
        'March',
        'April',
        'May',
        'June',
        'July',
        'August',
        'September',
        'October',
        'November',
        'December',
      ][date.month - 1];
      return date.year == today.year ? month : '$month ${date.year}';
    });
    result.add((
      heading: previous == label ? null : label,
      item: item,
      read: true,
    ));
    previous = label;
  }
  return result;
}

class _ActivityHeading extends StatelessWidget {
  const _ActivityHeading(this.label, {required this.first});
  final String label;
  final bool first;

  @override
  Widget build(BuildContext context) => Semantics(
    headingLevel: 2,
    child: Padding(
      padding: EdgeInsets.fromLTRB(
        Grid.gutter,
        first ? Grid.half : Grid.gutter,
        Grid.gutter,
        Grid.half,
      ),
      child: Text(
        label,
        key: ValueKey('activity-section-$label'),
        style: context.textTheme.titleLarge?.copyWith(
          color: context.colors.onSurface,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.5,
        ),
      ),
    ),
  );
}
