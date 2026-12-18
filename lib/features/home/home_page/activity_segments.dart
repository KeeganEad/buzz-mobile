part of '../home_page.dart';

class _ActivitySegments extends HookConsumerWidget {
  const _ActivitySegments({
    required this.progress,
    required this.selectedTab,
    required this.onChanged,
  });
  final Animation<double> progress;
  final ValueChanged<MobileTab> onChanged;
  final ValueNotifier<MobileTab> selectedTab;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final style = ios
        ? FilterChipBar.iosLabelStyle
        : context.textTheme.titleSmall!.copyWith(
            fontWeight: FontWeight.w600,
            fontSize: 16,
          );
    final selected = useValueListenable(selectedTab);
    final count = ref.watch(catchUpCountProvider);
    const labels = ['Updates', 'All Activity'];
    final suffix = count != null && count > 0 ? '· $count' : null;
    final direction = Directionality.of(context);
    double measure(String label) => (TextPainter(
      text: TextSpan(text: label, style: style),
      textDirection: direction,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout()).width;
    final labelWidth = measure(labels.first);
    final suffixWidth = suffix == null ? 0.0 : Grid.half + measure(suffix);
    final activity = measure(labels.last) + Grid.twelve + Grid.half;
    final height = FilterChipBar.slidingFilterHeight(context);
    final scroll = useScrollController(keepScrollOffset: false);
    // Both feeds host a copy of the strip. Keep the selected label visible
    // even when the other feed was the one scrolled to reach it.
    useEffect(() {
      void revealSelected() {
        if (!scroll.hasClients) return;
        final limit = scroll.position.maxScrollExtent;
        if (limit <= 0) return;
        final target = progress.value == 1 ? limit : 0.0;
        if (scroll.offset != target) scroll.jumpTo(target);
      }

      void settled(AnimationStatus status) {
        if (status == AnimationStatus.completed ||
            status == AnimationStatus.dismissed) {
          WidgetsBinding.instance.addPostFrameCallback((_) => revealSelected());
        }
      }

      settled(progress.status);
      progress.addStatusListener(settled);
      return () => progress.removeStatusListener(settled);
    }, [progress, height, count]);
    return LayoutBuilder(
      key: const ValueKey('inbox-tabs'),
      builder: (context, bounds) => AnimatedBuilder(
        animation: progress,
        builder: (context, _) {
          final t = progress.value;
          const gap = Grid.sm;
          final summary = labelWidth + suffixWidth * (1 - t);
          final width = (labelWidth + suffixWidth) * (1 - t) + activity * t;
          Widget tab(int index, MobileTab target) {
            final amount = index == 0 ? 1 - t : t;
            final color = Color.lerp(
              ios
                  ? FilterChipBar.inactiveLabelColor(context)
                  : context.colors.onSurfaceVariant,
              context.colors.onSurface,
              amount,
            )!;
            return SizedBox(
              width: (index == 0 ? summary : activity) + gap / 2,
              child: Semantics(
                selected: amount > .5,
                button: true,
                child: InkWell(
                  onTap: () => onChanged(target),
                  child: SizedBox(
                    height: height,
                    child: Padding(
                      padding: EdgeInsetsDirectional.only(
                        start: index == 1 ? gap / 2 : 0,
                        end: index == 0 ? gap / 2 : 0,
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.max,
                        children: [
                          Flexible(
                            child: Text(
                              labels[index],
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: style.copyWith(color: color),
                            ),
                          ),
                          // Collapse the count and its gap with the same swipe progress.
                          if (index == 0 && suffix != null) ...[
                            SizedBox(width: Grid.half * amount),
                            Align(
                              widthFactor: amount,
                              heightFactor: 1,
                              child: Offstage(
                                offstage: amount == 0,
                                child: Transform.scale(
                                  scale: amount,
                                  child: RollingCount(
                                    count: count!,
                                    prefix: '· ',
                                    hasUpdates:
                                        amount == 1 &&
                                        selected == MobileTab.home,
                                    style: style.copyWith(color: color),
                                    semanticsLabel: '$count unread',
                                  ),
                                ),
                              ),
                            ),
                          ],
                          if (index == 1 && t > 0) ...[
                            const SizedBox(width: Grid.half),
                            Transform.scale(
                              scale: t,
                              child: Icon(
                                BuzzIcons.chevronDown,
                                key: const ValueKey('activity-filter-chevron'),
                                size: Grid.twelve,
                                color: color,
                              ),
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            );
          }

          final strip = Stack(
            children: [
              Row(
                children: [tab(0, MobileTab.home), tab(1, MobileTab.activity)],
              ),
              PositionedDirectional(
                bottom: 0,
                start: (labelWidth + gap) * t,
                width: width,
                height: 2,
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: context.colors.onSurface,
                    borderRadius: BorderRadius.circular(2),
                  ),
                ),
              ),
            ],
          );
          final contentWidth = summary + gap + activity;
          if (labelWidth + suffixWidth + gap + activity <= bounds.maxWidth) {
            return strip;
          }
          return SingleChildScrollView(
            controller: scroll,
            scrollDirection: Axis.horizontal,
            child: SizedBox(width: contentWidth, child: strip),
          );
        },
      ),
    );
  }
}

/// Keep the detail behind the two sliding lists. It remains stationary even
/// when a drag is reversed or the selected tab changes during the animation.
class _InboxPager extends HookWidget {
  const _InboxPager({
    required this.progress,
    required this.split,
    required this.activitySelected,
    required this.visible,
    required this.children,
  });

  final Animation<double> progress;
  final bool split;
  final bool activitySelected;
  final bool visible;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final pane = DuoToolbarScope.maybeOf(context);
    final strip = pane?.strip;
    // Hold both the divider and fold inset while another tab resizes.
    final current = split ? DuoWorkspaceSplit.of(context) : null;
    final held = useRef(current);
    if (visible || !split || held.value == null) held.value = current;
    final listWidth = held.value?.divider;
    final left = strip?.side == FoldStripSide.left ? strip!.width : 0.0;
    final right = (held.value?.book?.width ?? 0) / 2;
    Widget page(int index, Widget child) => AnimatedBuilder(
      animation: progress,
      child: child,
      builder: (context, child) => Offstage(
        offstage:
            !(split && index == 1 && activitySelected) &&
            (index - progress.value).abs() >= 1,
        child: child,
      ),
    );
    return ClipRect(
      child: Stack(
        fit: StackFit.expand,
        children: [
          page(1, children[1]),
          Positioned(
            left: 0,
            width: listWidth,
            right: listWidth == null ? 0 : null,
            top: 0,
            bottom: 0,
            child: page(
              0,
              MediaQueryOverride(
                transform: (media) => listWidth == null
                    ? media
                    : media.copyWith(size: Size(listWidth, media.size.height)),
                child: pane == null
                    ? children[0]
                    : DuoToolbarScope(
                        strip: strip,
                        active: pane.active,
                        leadingSlots: pane.leadingSlots,
                        besideConversation: split || pane.besideConversation,
                        showsAdjacentConversation:
                            visible &&
                            !activitySelected &&
                            pane.showsAdjacentConversation,
                        contentInsets: split
                            ? EdgeInsets.only(left: left, right: right)
                            : pane.contentInsets,
                        child: children[0],
                      ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _InboxSlide extends StatelessWidget {
  const _InboxSlide({
    required this.index,
    required this.progress,
    required this.activity,
    required this.enabled,
    required this.prepare,
    required this.select,
    required this.child,
  });
  final int index;
  final AnimationController progress;
  final bool activity, enabled;
  final VoidCallback prepare;
  final ValueChanged<bool> select;
  final Widget child;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, bounds) {
      final sign = Directionality.of(context) == TextDirection.ltr ? 1.0 : -1.0;
      // Let row and card read actions win
      // horizontal drags before the pager handles unclaimed space.
      final gestures = MediaQuery.gestureSettingsOf(context);
      return inboxGestureSlop(
        context,
        GestureDetector(
          behavior: HitTestBehavior.translucent,
          dragStartBehavior: DragStartBehavior.down,
          excludeFromSemantics: true,
          onHorizontalDragStart: enabled
              ? (_) {
                  progress.stop();
                  prepare();
                }
              : null,
          onHorizontalDragUpdate: enabled
              ? (details) {
                  progress.value -= sign * details.delta.dx / bounds.maxWidth;
                }
              : null,
          onHorizontalDragCancel: enabled
              ? () {
                  if (!progress.isAnimating &&
                      progress.value != (activity ? 1 : 0)) {
                    select(activity);
                  }
                }
              : null,
          onHorizontalDragEnd: enabled
              ? (details) {
                  final velocity = sign * details.velocity.pixelsPerSecond.dx;
                  final threshold = math.min(.25, 64 / bounds.maxWidth);
                  final crossed = activity
                      ? progress.value <= 1 - threshold
                      : progress.value >= threshold;
                  select(
                    velocity.abs() > 400 ? velocity < 0 : crossed != activity,
                  );
                }
              : null,
          child: MediaQueryOverride(
            transform: (media) => media.copyWith(gestureSettings: gestures),
            child: ClipRect(
              child: AnimatedBuilder(
                animation: progress,
                child: InboxPageOffset(
                  progress: progress,
                  index: index,
                  distance: bounds.maxWidth,
                  child: child,
                ),
                builder: (context, child) => FractionalTranslation(
                  translation: Offset(sign * (index - progress.value), 0),
                  child: ClipRect(child: child),
                ),
              ),
            ),
          ),
        ),
      );
    },
  );
}

void _settleInbox(
  AnimationController page,
  MobileTab tab, {
  required bool animate,
}) {
  final target = tab == MobileTab.activity ? 1.0 : 0.0;
  if (!animate) {
    page.value = target;
  } else {
    // A full slide takes 220 ms. Shorten the finish after a drag.
    final remaining = (target - page.value).abs();
    page.animateTo(
      target,
      duration: Duration(
        milliseconds: math.max(150, (220 * remaining).round()),
      ),
      curve: Curves.easeOut,
    );
  }
}

// Activity and Agents end above the floating bar's real top, which grows
// with the system's bottom inset, not above a fixed reserve.
// As on the platform, padding is what the keyboard leaves of that inset,
// so a sheet over a chat sits on the keyboard, not above the bar's room.
MediaQueryData _bottomRoom(MediaQueryData media, double bottom) =>
    media.copyWith(
      padding: media.viewPadding.copyWith(
        bottom: math.max(0, bottom - media.viewInsets.bottom),
      ),
      viewPadding: media.viewPadding.copyWith(bottom: bottom),
    );

Widget Function(int, Widget) _useInboxSlide(
  AnimationController page,
  ValueNotifier<bool> prepared,
  MobileTab currentTab,
  bool pagingEnabled,
  bool Function(MobileTab) switchByGesture,
  ValueChanged<MobileTab> settle,
) {
  final homeSelected = currentTab == MobileTab.home;
  final activitySelected = currentTab == MobileTab.activity;
  // Folding can dispose the drag recognizer without an end or cancel.
  // Restore the selected segment before its compact detail is painted.
  useEffect(() {
    if (!pagingEnabled && (homeSelected || activitySelected)) {
      final target = activitySelected ? 1.0 : 0.0;
      // A running settle already targets this tab. Let it finish under a chat push.
      if (!page.isAnimating && page.value != target) page.value = target;
    }
    return null;
  }, [pagingEnabled, homeSelected, activitySelected]);
  Widget slide(int index, Widget child) => _InboxSlide(
    index: index,
    progress: page,
    activity: activitySelected,
    enabled: pagingEnabled,
    prepare: () => prepared.value = true,
    select: (activity) {
      final next = activity ? MobileTab.activity : MobileTab.home;
      if (next == currentTab || !switchByGesture(next)) {
        settle(currentTab);
      }
    },
    child: child,
  );
  return slide;
}

void _pushSearch(
  BuildContext context,
  double? sidebarWidth,
  bool reducedMotion,
) {
  Navigator.of(context).push(
    BottomUpPageRoute<void>(
      builder: (_) => CoveredRouteKeyboardInsets(
        child: AdaptiveConversationDestination(
          preferredListWidth: sidebarWidth,
          listToolbarSlots: 1,
          child: const SearchPage(),
        ),
      ),
      reducedMotion: reducedMotion,
    ),
  );
}

void _pushInbox(
  BuildContext context,
  double? sidebarWidth,
  bool reducedMotion,
) {
  Navigator.of(context).push(
    BottomUpPageRoute<void>(
      builder: (_) => AdaptiveConversationDestination(
        preferredListWidth: sidebarWidth,
        listToolbarSlots: 1,
        child: ActivityPage(attentionGroups: attentionGroupsProvider),
      ),
      reducedMotion: reducedMotion,
    ),
  );
}
