part of '../home_page.dart';

class _ActivitySegments extends HookConsumerWidget {
  const _ActivitySegments({
    required this.filtersOpen,
    required this.type,
    required this.sender,
    required this.progress,
    required this.selectedTab,
    required this.onChanged,
  });
  final ValueListenable<bool> filtersOpen;
  final ValueNotifier<InboxFilter> type;
  final ValueNotifier<String> sender;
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
    final choice = activityFilterTitle(
      useValueListenable(type),
      useValueListenable(sender),
    );
    final reduced = reduceMotionOf(context);
    final activityStrip =
        context.dependOnInheritedWidgetOfExactType<InboxPageOffset>()?.index ==
        1;
    final roll = useAnimationController(
      duration: const Duration(milliseconds: 320),
      initialValue: 1,
    );
    // The shared sheet can change several choices while it covers the tabs.
    // Roll once from the last visible label when the sheet closes.
    final visible = useRef(choice);
    final from = useRef(choice);
    final covered = useValueListenable(filtersOpen);
    useEffect(() {
      if (covered) return null;
      final before = visible.value;
      visible.value = choice;
      if (activityStrip &&
          !reduced &&
          selected == MobileTab.activity &&
          before != choice) {
        from.value = before;
        // Paint the changed feed before starting the roll. Its first layout
        // can otherwise consume the most visible frames of the transition.
        roll.value = 0;
        var active = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (active) roll.forward();
        });
        return () => active = false;
      } else {
        roll.value = 1;
      }
      return null;
    }, [choice, covered, reduced, selected, activityStrip]);
    final title = visible.value;
    final labels = ['Updates', title.text];
    // Retire the last visible count with the row. Accessibility and live
    // counts reflect the read immediately, even while its digits fade.
    final lastCount = useRef<int?>(null);
    final countExit = useAnimationController(
      duration: UnreadExit.collapseDuration,
      initialValue: 1,
    );
    final animateCount =
        selected == MobileTab.home &&
        !activityStrip &&
        TickerMode.valuesOf(context).enabled &&
        !reduced;
    useEffect(() {
      if (animateCount && count == 0 && (lastCount.value ?? 0) > 0) {
        // Start with the card after the read has laid out the new feed.
        countExit.value = 0;
        var active = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (active) countExit.forward();
        });
        return () => active = false;
      } else {
        countExit.value = 1;
        lastCount.value = animateCount ? count : null;
      }
      return null;
    }, [count, animateCount]);
    final displayed = countExit.isCompleted ? count : lastCount.value;
    final suffix = displayed != null && displayed > 0 ? '· $displayed' : null;
    final direction = Directionality.of(context);
    double measure(String label) => (TextPainter(
      text: TextSpan(text: label, style: style),
      textDirection: direction,
      textScaler: MediaQuery.textScalerOf(context),
    )..layout()).width;
    final labelWidth = measure(labels.first);
    final fullSuffixWidth = suffix == null ? 0.0 : Grid.half + measure(suffix);
    final targetWidth = measure(labels.last);
    final startWidth = roll.isCompleted
        ? targetWidth
        : measure(from.value.text);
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
      void trackTitle() => settled(progress.status);
      roll.addListener(trackTitle);
      return () {
        roll.removeListener(trackTitle);
        progress.removeStatusListener(settled);
      };
    }, [progress, height, count, title]);
    return LayoutBuilder(
      key: const ValueKey('inbox-tabs'),
      builder: (context, bounds) => AnimatedBuilder(
        animation: Listenable.merge([progress, roll, countExit]),
        builder: (context, _) {
          final t = progress.value;
          final phase = Curves.easeInOutCubic.transform(roll.value);
          final activity =
              startWidth +
              (targetWidth - startWidth) * phase +
              Grid.twelve +
              Grid.half;
          const gap = Grid.sm;
          final factor = count == 0
              ? 1 - UnreadExit.collapseCurve.transform(countExit.value)
              : 1.0;
          final suffixWidth = fullSuffixWidth * factor;
          final summary = labelWidth + suffixWidth * (1 - t);
          final width = (labelWidth + suffixWidth) * (1 - t) + activity * t;
          Widget countLabel(String text, TextStyle style, double amount) {
            if (count == 0) {
              return ExcludeSemantics(
                child: Opacity(
                  opacity: 1 - UnreadExit.fadeCurve.transform(countExit.value),
                  child: Text(text, style: style),
                ),
              );
            }
            return RollingCount(
              count: count!,
              prefix: '· ',
              hasUpdates: amount == 1 && selected == MobileTab.home,
              style: style,
              semanticsLabel: '$count unread',
            );
          }

          Widget tab(int index, MobileTab target) {
            final amount = index == 0 ? 1 - t : t;
            final color = Color.lerp(
              ios
                  ? FilterChipBar.inactiveLabelColor(context)
                  : context.colors.onSurfaceVariant,
              context.colors.onSurface,
              amount,
            )!;
            // Fade the glyph itself so each frame avoids an opacity layer.
            final accessory = defaultTargetPlatform == TargetPlatform.android
                ? color.withValues(alpha: color.a * amount)
                : color;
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
                            child: index == 1 && !roll.isCompleted
                                ? _RollingActivityTitle(
                                    before: from.value.text,
                                    after: title.text,
                                    forward: title.order > from.value.order,
                                    phase: phase,
                                    style: style.copyWith(color: color),
                                  )
                                : Text(
                                    labels[index],
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: style.copyWith(color: color),
                                  ),
                          ),
                          // Collapse the count and its gap with the same swipe progress.
                          if (index == 0 && suffix != null && factor > 0) ...[
                            SizedBox(width: Grid.half * amount * factor),
                            Align(
                              widthFactor: amount * factor,
                              heightFactor: 1,
                              child: Offstage(
                                offstage: amount == 0,
                                child: Transform.scale(
                                  scale: amount * factor,
                                  child: countLabel(
                                    suffix,
                                    style.copyWith(color: accessory),
                                    amount,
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
                                color: accessory,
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

class _InboxViewport extends CustomClipper<Rect> {
  const _InboxViewport(this.insets);
  final EdgeInsets insets;

  @override
  Rect getClip(Size size) => insets.deflateRect(Offset.zero & size);

  @override
  bool shouldReclip(_InboxViewport oldClipper) => insets != oldClipper.insets;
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
      // Both halves of the stationary tabs need the same canvas while the
      // lists move. Use the same progress for drags, reversals and taps.
      final theme = Theme.of(context);
      final hasRail = DuoToolbarScope.maybeStripOf(context) != null;
      // Keep the rail outside the moving viewport. Each list already pads
      // its content, so moving by the entire screen would leave a gap.
      final insets = hasRail && isCompactDuoWindow(context)
          ? duoContentInsetsOf(context)
          : EdgeInsets.zero;
      final viewport = insets.horizontal > 0 ? _InboxViewport(insets) : null;
      final distance = math.max(1.0, bounds.maxWidth - insets.horizontal);
      final blendCanvas = hasRail && theme.brightness == Brightness.light;
      final updatesColor = blendCanvas
          ? utilitySurfaceThemeData(theme).scaffoldBackgroundColor
          : null;
      return inboxGestureSlop(
        context,
        GestureDetector(
          behavior: HitTestBehavior.deferToChild,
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
                  progress.value -= sign * details.delta.dx / distance;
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
                  final threshold = math.min(.25, 64 / distance);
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
            child: AnimatedBuilder(
              animation: progress,
              child: InboxPageOffset(
                progress: progress,
                index: index,
                distance: distance,
                paintsCanvas: blendCanvas,
                child: child,
              ),
              builder: (context, child) {
                // Activity is the back page during the slide. Updates takes
                // over the full background when Activity goes offstage.
                final paintsBackground =
                    blendCanvas && (index == 1 || progress.value == 0);
                return Stack(
                  fit: StackFit.expand,
                  children: [
                    // Keep the stationary canvas out of the hit test so the
                    // exposed rows on the other page can receive pointer down.
                    IgnorePointer(
                      child: ColoredBox(
                        key: ValueKey('inbox-canvas-$index'),
                        color: paintsBackground
                            ? Color.lerp(
                                updatesColor,
                                theme.colorScheme.surface,
                                progress.value,
                              )!
                            : Colors.transparent,
                      ),
                    ),
                    ClipRect(
                      clipper: viewport,
                      child: Transform.translate(
                        offset: Offset(
                          sign * (index - progress.value) * distance,
                          0,
                        ),
                        child: ClipRect(clipper: viewport, child: child),
                      ),
                    ),
                  ],
                );
              },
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
    // Ease into a full Android tab switch. Preserve the immediate response
    // when finishing a drag or reversing an in-flight transition.
    final remaining = (target - page.value).abs();
    final androidTap =
        defaultTargetPlatform == TargetPlatform.android && remaining == 1;
    page.animateTo(
      target,
      duration: Duration(
        milliseconds: androidTap
            ? 300
            : math.max(150, (220 * remaining).round()),
      ),
      curve: androidTap ? Curves.easeInOut : Curves.easeOut,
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

class _RollingActivityTitle extends StatelessWidget {
  const _RollingActivityTitle({
    required this.before,
    required this.after,
    required this.forward,
    required this.phase,
    required this.style,
  });
  final String before, after;
  final bool forward;
  final double phase;
  final TextStyle style;

  @override
  Widget build(BuildContext context) {
    final sign = forward ? 1.0 : -1.0;
    Widget line(String text, double offset, double opacity) =>
        FractionalTranslation(
          translation: Offset(0, sign * offset),
          child: Opacity(
            opacity: opacity,
            child: Text(
              text,
              style: style,
              maxLines: 1,
              softWrap: false,
              overflow: TextOverflow.visible,
            ),
          ),
        );
    return Semantics(
      label: after,
      excludeSemantics: true,
      child: ClipRect(
        child: Stack(
          alignment: AlignmentDirectional.centerStart,
          children: [
            line(before, -phase, 1 - phase),
            line(after, 1 - phase, phase),
          ],
        ),
      ),
    );
  }
}

MediaQueryData _withListFooter(MediaQueryData media, double footer) =>
    media.copyWith(
      padding: media.padding.copyWith(bottom: media.padding.bottom + footer),
      viewPadding: media.viewPadding.copyWith(
        bottom: media.viewPadding.bottom + footer,
      ),
    );
