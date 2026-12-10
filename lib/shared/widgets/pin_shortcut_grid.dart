import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../theme/theme.dart';
import 'adaptive_conversation_pane.dart';
import 'duo_toolbar.dart';
import 'leading_section.dart';

const _compactSlotSize = 80.0;

bool usesPhonePinLayout(BuildContext context, {required bool duoPins}) =>
    !duoPins && MediaQuery.sizeOf(context).shortestSide < 600;

String? selectedPinId(BuildContext context) =>
    DuoToolbarScope.showsAdjacentConversationOf(context)
    ? ConversationPaneScope.maybeOf(context)?.selectedId
    : null;

/// Pin shortcuts scroll horizontally when they exceed the available width.
class PinShortcutGrid<T> extends HookWidget {
  const PinShortcutGrid({
    this.duoPins = false,
    required this.items,
    required this.label,
    required this.onOpen,
    required this.onLongPress,
    required this.idOf,
    required this.artwork,
    required this.decorate,
    super.key,
  });
  final bool duoPins;
  final List<T> items;
  final String Function(T) label;
  final ValueChanged<T> onOpen;
  final ValueChanged<T> onLongPress;
  final String Function(T) idOf;
  final Widget Function(T) artwork;
  final Widget Function(BuildContext, Widget) decorate;

  static const _duration = Duration(milliseconds: 280);

  @override
  Widget build(BuildContext context) {
    final scroll = useScrollController(keepScrollOffset: false);
    final previous = usePrevious(items) ?? items;
    final held = useState<List<T>?>(null);
    final entering = useState(<String>{});
    final reflow = useRef<Timer?>(null);
    final reveal = useRef<Timer?>(null);
    useEffect(() {
      final ids = items.map((c) => idOf(c)).toSet();
      final added = ids.difference(previous.map((c) => idOf(c)).toSet());
      if (added.isNotEmpty) {
        entering.value = {...entering.value.where(ids.contains), ...added};
        reveal.value?.cancel();
        reveal.value = Timer(_duration, () => entering.value = {});
      }
      if (previous.any((c) => !ids.contains(idOf(c)))) {
        held.value ??= List.of(previous);
        reflow.value?.cancel();
        reflow.value = Timer(_duration, () => held.value = null);
      }
      if (held.value case final slots?) {
        final heldIds = slots.map((c) => idOf(c)).toSet();
        slots.addAll(items.where((c) => heldIds.add(idOf(c))));
      }
      return null;
    }, [items]);
    useEffect(
      () => () {
        reflow.value?.cancel();
        reveal.value?.cancel();
      },
      const [],
    );
    final rail = duoPins ? duoContentInsetsOf(context) : EdgeInsets.zero;
    final scrollInsets =
        duoPins || usesPhonePinLayout(context, duoPins: duoPins)
        ? EdgeInsets.only(
            left: rail.left + Grid.gutter,
            right: rail.right + Grid.gutter,
          )
        : EdgeInsets.zero;
    final outerInset = scrollInsets == EdgeInsets.zero ? Grid.xs : 0.0;
    return items.isEmpty
        ? const SizedBox.shrink()
        : Padding(
            padding: EdgeInsets.symmetric(horizontal: outerInset),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final available = math.max(
                  1.0,
                  constraints.maxWidth - scrollInsets.horizontal,
                );
                const gap = Grid.twelve;
                final phone =
                    defaultTargetPlatform == TargetPlatform.iOS &&
                    MediaQuery.sizeOf(context).shortestSide < 600 &&
                    !duoPins;
                final baseSlotSize = phone
                    ? math
                          .min(104.0, (available - 2 * gap) / 3)
                          .clamp(1.0, 104.0)
                          .toDouble()
                    : _compactSlotSize;
                final slotSize = baseSlotSize * .85;
                final capacity = phone
                    ? 3
                    : math.max(
                        1,
                        ((available + gap) / (slotSize + gap)).floor(),
                      );
                final duration = MediaQuery.disableAnimationsOf(context)
                    ? Duration.zero
                    : _duration;
                final current = {for (final item in items) idOf(item): item};
                final slots = duration == Duration.zero
                    ? items
                    : held.value ?? items;
                final count = slots.length;
                final overflow = count > capacity;
                final columns = math.min(count, capacity);
                final split = !overflow && count <= 2;
                final cellWidth = available / columns;
                final startInset = split
                    ? math.max(0.0, (cellWidth - slotSize) / 2)
                    : 0.0;
                final step = overflow
                    ? slotSize + gap
                    : split
                    ? cellWidth
                    : columns == 1
                    ? 0.0
                    : (available - slotSize) / (columns - 1);
                final stripWidth = overflow
                    ? (count - 1) * step + slotSize
                    : available;
                final maxOffset = math.max(
                  0.0,
                  stripWidth + scrollInsets.horizontal - constraints.maxWidth,
                );
                const captionSize = 12.0;
                const captionLineHeight = 1.25;
                final captionColor =
                    Theme.of(context).brightness == Brightness.light &&
                        !MediaQuery.highContrastOf(context)
                    ? const Color(0xFF6D6D6D)
                    : context.colors.onSurfaceVariant;
                final captionHeight =
                    MediaQuery.textScalerOf(context).scale(captionSize) *
                    captionLineHeight;
                final rowHeight = slotSize + captionHeight.ceilToDouble();
                Widget slot(T item, int index, {bool leaving = false}) {
                  final name = label(item);
                  final start = startInset + index * step;
                  final leading =
                      Directionality.of(context) == TextDirection.ltr
                      ? scrollInsets.left
                      : scrollInsets.right;
                  final hidden =
                      leaving ||
                      (duration != Duration.zero &&
                          entering.value.contains(idOf(item)));
                  Widget buildArtwork(BuildContext context) {
                    final started = useRef(false);
                    final visibleOnce = useListenableSelector(
                      started.value ? null : scroll,
                      () {
                        if (started.value) return true;
                        final offset = scroll.hasClients
                            ? scroll.offset.clamp(0.0, maxOffset)
                            : 0.0;
                        final left = leading + start - offset;
                        if (!hidden &&
                            left < constraints.maxWidth &&
                            left + slotSize > 0) {
                          started.value = true;
                        }
                        return started.value;
                      },
                    );
                    return visibleOnce
                        ? artwork(item)
                        : const SizedBox.expand();
                  }

                  void hold() => onLongPress(item);
                  final child = IgnorePointer(
                    ignoring: hidden,
                    child: ExcludeSemantics(
                      excluding: hidden,
                      child: TweenAnimationBuilder<double>(
                        tween: Tween(begin: 0.0, end: hidden ? 0.0 : 1.0),
                        duration: duration,
                        curve: Curves.easeOutQuad,
                        builder: (_, scale, child) =>
                            Transform.scale(scale: scale, child: child),
                        child: decorate(
                          context,
                          Semantics(
                            button: true,
                            onLongPress: hold,
                            selected: selectedPinId(context) == idOf(item),
                            onTap: () => onOpen(item),
                            label: 'Open pinned $name',
                            excludeSemantics: true,
                            child: Tooltip(
                              triggerMode: TooltipTriggerMode.manual,
                              message: name,
                              child: InkWell(
                                onLongPress: hold,
                                customBorder: const CircleBorder(),
                                onTap: () => onOpen(item),
                                child: SizedBox(
                                  width: slotSize,
                                  child: Column(
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      SizedBox.square(
                                        dimension: slotSize,
                                        child: FittedBox(
                                          child: SizedBox.square(
                                            dimension: _compactSlotSize,
                                            child: HookBuilder(
                                              builder: buildArtwork,
                                            ),
                                          ),
                                        ),
                                      ),
                                      Transform.translate(
                                        // The portrait fills 80% of its square slot.
                                        offset: Offset(0, -slotSize * .05),
                                        child: Text(
                                          name,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          textAlign: TextAlign.center,
                                          style: TextStyle(
                                            fontSize: captionSize,
                                            height: captionLineHeight,
                                            color: captionColor,
                                          ),
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                  );
                  return AnimatedPositionedDirectional(
                    key: ValueKey(idOf(item)),
                    duration: duration,
                    curve: Curves.easeOutQuad,
                    start: start,
                    top: 0,
                    child: child,
                  );
                }

                Widget buildSlot(int i) => slot(
                  current[idOf(slots[i])] ?? slots[i],
                  i,
                  leaving: !current.containsKey(idOf(slots[i])),
                );
                final strip = SingleChildScrollView(
                  controller: scroll,
                  scrollDirection: Axis.horizontal,
                  padding: scrollInsets,
                  child: SizedBox(
                    width: stripWidth,
                    child: Stack(
                      children: [for (var i = 0; i < count; i++) buildSlot(i)],
                    ),
                  ),
                );
                // The artwork starts 10% into its slot and the caption is
                // raised by 5%. Leading, the artwork starts the controls' gap
                // below them; otherwise the visible gaps around the strip
                // balance.
                final topGap = LeadingSection.leads(context)
                    ? math.max(0.0, Grid.xxs - slotSize * .1)
                    : Grid.inventorySectionTopInset - Grid.xxs - slotSize * .05;
                return Padding(
                  padding: EdgeInsets.only(top: topGap),
                  child: SizedBox(height: rowHeight, child: strip),
                );
              },
            ),
          );
  }
}
