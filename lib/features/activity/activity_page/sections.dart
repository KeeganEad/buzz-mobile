part of '../activity_page.dart';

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

/// The feed is newest first. Partition once without sorting each section.
List<({String section, String? heading, InboxItem item, bool read})>
_activitySections(
  List<InboxItem> items,
  bool Function(InboxItem) isDone,
  DateTime today, {
  required bool groupUnread,
  Set<InboxItem> retained = const {},
}) {
  final unread = <InboxItem>[];
  final dated = <({InboxItem item, bool read})>[];
  for (final item in items) {
    final read = isDone(item);
    if (groupUnread && (!read || retained.contains(item))) {
      unread.add(item);
    } else {
      dated.add((item: item, read: read));
    }
  }
  final result =
      <({String section, String? heading, InboxItem item, bool read})>[];
  for (final item in unread) {
    result.add((
      section: 'Unread',
      heading: result.isEmpty ? 'Unread' : null,
      item: item,
      read: retained.contains(item) && isDone(item),
    ));
  }
  String? previous;
  final midnight = DateTime.utc(today.year, today.month, today.day);
  final labels = <DateTime, String>{};
  for (final (:item, :read) in dated) {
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
      section: label,
      heading: previous == label ? null : label,
      item: item,
      read: read,
    ));
    previous = label;
  }
  return result;
}

class _ActivityHeading extends StatelessWidget {
  const _ActivityHeading(
    this.label, {
    required this.first,
    this.compact = false,
  });
  final bool compact;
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
        compact ? Grid.xxs : Grid.half,
      ),
      child: Text(
        label,
        key: ValueKey('activity-section-$label'),
        style:
            (compact
                    ? context.textTheme.titleMedium
                    : context.textTheme.titleLarge)
                ?.copyWith(
                  color: context.colors.onSurface,
                  fontWeight: compact ? FontWeight.w600 : FontWeight.w700,
                  letterSpacing: -0.5,
                ),
      ),
    ),
  );
}

Widget _activityList(
  BuildContext context,
  List<({String section, String? heading, InboxItem item, bool read})>
  sections, {
  required Color pageColor,
  required bool segmented,
  required bool stickyDates,
  required List<Widget> manualRows,
  required Animation<double>? headingExit,
  required Map<String, AnimationController> exits,
  required Map<InboxItem, _HeldActivity> retained,
  required bool reduce,
  required Widget Function(int, InboxItem, bool) rowFor,
}) {
  Widget buildRow(BuildContext context, int index) {
    final (:heading, :item, :read, section: _) = sections[index];
    final exit = read && !reduce ? exits[item.id] : null;
    final lastUnread =
        heading == 'Unread' &&
        (sections.length == 1 || sections[1].heading != null);
    final action = retained[item]?.action;
    Widget row = rowFor(index, item, read);
    if (exit != null) {
      row = action == null
          ? UnreadExit(animation: exit, child: row)
          : _explicitReadExit(
              context,
              exit,
              row,
              swiped: action == _ReadAction.swipe,
            );
    }
    Widget? label;
    Widget? gap;
    if (!stickyDates &&
        heading != null &&
        !(manualRows.isNotEmpty && heading == 'Unread')) {
      // The first date loses its inter-section padding with the last
      // unread row. Collapse that space on the same clock as the row.
      final previousExit =
          index == 1 &&
              sections.first.heading == 'Unread' &&
              sections.first.read &&
              !reduce
          ? exits[sections.first.item.id]
          : null;
      if (previousExit != null) {
        gap = UnreadExit(
          animation: previousExit,
          child: const SizedBox(height: Grid.gutter - Grid.half),
        );
      }
      label = _ActivityHeading(heading, first: index == 0 || gap != null);
      if (lastUnread && exit != null) {
        label = UnreadExit(animation: exit, child: label);
      }
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [?gap, ?label, row],
    );
  }

  if (stickyDates) {
    final starts = [
      for (var i = 0; i < sections.length; i++)
        if (sections[i].heading != null) i,
      sections.length,
    ];
    final hasUnread = sections.isNotEmpty && sections.first.heading == 'Unread';
    Widget group(int start, int end) {
      final first = sections[start];
      final label = first.heading!;
      final heading = _ActivityHeading(label, first: true, compact: true);
      final exit = exits[first.item.id];
      final leaving =
          label == 'Unread' &&
          manualRows.isEmpty &&
          end - start == 1 &&
          first.read &&
          !reduce;
      return SliverMainAxisGroup(
        key: ValueKey(label),
        slivers: [
          _PinnedDate(
            surface: context.colors.surface,
            child: leaving && exit != null
                ? UnreadExit(animation: exit, child: heading)
                : heading,
          ),
          if (label == 'Unread' && manualRows.isNotEmpty)
            SliverList.list(children: manualRows),
          _DateRows(
            count: end - start,
            builder: (context, i) => buildRow(context, start + i),
          ),
        ],
      );
    }

    return SliverMainAxisGroup(
      slivers: [
        if (!hasUnread && manualRows.isNotEmpty)
          _manualUnreadSection(context, manualRows, true, headingExit),
        for (var i = 1; i < starts.length; i++) group(starts[i - 1], starts[i]),
        SliverToBoxAdapter(
          child: SizedBox(height: _activityScrollPadding(context).bottom),
        ),
      ],
    );
  } else {
    return DecoratedSliver(
      decoration: BoxDecoration(
        color: pageColor,
        borderRadius: const BorderRadius.vertical(
          top: Radius.circular(Radii.dialog),
        ),
      ),
      sliver: SliverPadding(
        padding: _activityScrollPadding(
          context,
          top:
              segmented &&
                  manualRows.isNotEmpty &&
                  sections.first.heading == 'Unread'
              ? 0
              : Grid.xxs,
        ),
        sliver: SliverList.builder(
          itemCount: sections.length,
          itemBuilder: buildRow,
        ),
      ),
    );
  }
}

/// Keep the end position of a scrolled-past section without retaining a
/// channel row. A count change must not rebuild rows just to find that end.
class _DateRows extends SliverList {
  _DateRows({required int count, required IndexedWidgetBuilder builder})
    : super(
        delegate: SliverChildBuilderDelegate(
          (context, i) =>
              i == count ? const SizedBox.shrink() : builder(context, i),
          childCount: count + 1,
        ),
      );

  @override
  _RenderDateRows createRenderObject(BuildContext context) =>
      _RenderDateRows(childManager: context as SliverMultiBoxAdaptorElement);
}

class _RenderDateRows extends RenderSliverList {
  _RenderDateRows({required super.childManager});

  double? _extent;

  @override
  void performLayout() {
    final start = constraints.scrollOffset + constraints.cacheOrigin;
    final count = childManager.childCount - 1;
    final estimate = (activityAvatarSize + _inboxRowPadding.vertical) * count;
    final extent = _extent ?? estimate;
    if (constraints.remainingCacheExtent == 0 || start >= extent) {
      childManager.didStartLayout();
      // Otherwise Flutter probes row zero on the next delegate update.
      childManager.setDidUnderflow(false);
      // A cancelled swipe can release its keep-alive after the last
      // onstage child has gone. Sweep the retained children too.
      collectGarbage(childCount, 0);
      final space = start > 0 ? extent : estimate;
      geometry = SliverGeometry(scrollExtent: space, maxPaintExtent: space);
      childManager.didFinishLayout();
      return;
    }
    // Re-enter from the bottom without constructing every intervening row.
    if (firstChild == null && start > extent / 2) {
      addInitialChild(index: count, layoutOffset: extent);
    }
    super.performLayout();
    final correction = geometry!.scrollOffsetCorrection;
    if (correction != null) {
      // The viewport retries at the corrected offset. Move the cached end
      // with it so a taller leading row cannot evict itself on each retry.
      _extent = extent + correction;
    } else if (geometry!.scrollExtent > 0) {
      _extent = geometry!.scrollExtent;
    }
  }
}

Widget _manualUnreadSection(
  BuildContext context,
  List<Widget> rows,
  bool sticky,
  Animation<double>? exit,
) {
  final label = _ActivityHeading('Unread', first: true, compact: sticky);
  final heading = exit == null
      ? label
      : UnreadExit(animation: exit, child: label);
  if (!sticky) return SliverList.list(children: [heading, ...rows]);
  return SliverMainAxisGroup(
    slivers: [
      _PinnedDate(surface: context.colors.surface, child: heading),
      SliverList.list(children: rows),
    ],
  );
}

/// SliverMainAxisGroup pushes its pinned child up *after* laying it out.
/// Fade the title by that displacement, leaving the backing fully opaque.
class _PinnedDate extends SingleChildRenderObjectWidget {
  _PinnedDate({required this.surface, required Widget child})
    : super(child: PinnedHeaderSliver(child: child));

  final Color surface;

  @override
  _RenderPinnedDate createRenderObject(BuildContext context) =>
      _RenderPinnedDate(surface);

  @override
  void updateRenderObject(
    BuildContext context,
    _RenderPinnedDate renderObject,
  ) => renderObject.surface = surface;
}

class _RenderPinnedDate extends RenderProxySliver {
  _RenderPinnedDate(this._surface);

  Color _surface;
  set surface(Color value) {
    if (value == _surface) return;
    _surface = value;
    markNeedsPaint();
  }

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  void paint(PaintingContext context, Offset offset) {
    final height = geometry!.scrollExtent;
    if (height == 0) return;
    final origin = geometry!.paintOrigin;
    final actual = (parentData! as SliverPhysicalParentData).paintOffset.dy;
    final pushed = (origin - actual).clamp(0.0, height);
    final extension = origin > 0 ? inboxDateOverlap : 0.0;
    context.canvas.drawRect(
      Rect.fromLTWH(
        offset.dx,
        offset.dy - extension,
        constraints.crossAxisExtent,
        height + extension,
      ),
      Paint()..color = _surface,
    );
    if (pushed == 0 || pushed >= height) {
      layer = null;
      if (pushed == 0) super.paint(context, offset);
      return;
    }
    final alpha = (255 * (1 - pushed / height)).round();
    layer = context.pushOpacity(
      offset,
      alpha,
      super.paint,
      oldLayer: layer as OpacityLayer?,
    );
  }
}
