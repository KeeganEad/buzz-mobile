part of '../compose_bar.dart';

/// The chat's agents as a menu above the composer, where the `@` chooser
/// sits. A tap adds or removes that agent and the menu stays open; a
/// checkmark shows each selected agent.
class _AudiencePicker extends StatelessWidget {
  const _AudiencePicker({
    super.key,
    required this.source,
    required this.cursor,
    required this.scroll,
    required this.removeUnavailable,
    required this.zoom,
    required this.agents,
    required this.selected,
    required this.onToggle,
  });

  final ValueNotifier<int?> cursor;
  final ScrollController scroll;

  // Keep focus in the field so typing and Escape work during navigation.
  void navigate(LogicalKeyboardKey key) {
    final count = agents.length + (removeUnavailable == null ? 0 : 1);
    if (count == 0) return;
    if (key == LogicalKeyboardKey.enter ||
        key == LogicalKeyboardKey.numpadEnter) {
      final i = cursor.value;
      if (i == null || i >= count) return;
      if (i == agents.length) {
        removeUnavailable?.call();
      } else {
        onToggle(agents[i].pubkey);
      }
      return;
    }
    final down = key == LogicalKeyboardKey.arrowDown;
    final next = ((cursor.value ?? (down ? -1 : 0)) + (down ? 1 : -1)) % count;
    cursor.value = next;
    if (scroll.hasClients) {
      final pos = scroll.position;
      final top = next * (Grid.xl + _rowGap);
      final bottom = top + Grid.xl + 2 * appMenuInset;
      if (top < pos.pixels || bottom > pos.pixels + pos.viewportDimension) {
        scroll.jumpTo(
          (top < pos.pixels ? top : bottom - pos.viewportDimension).clamp(
            0.0,
            pos.maxScrollExtent,
          ),
        );
      }
    }
  }

  final Offset? source;
  final VoidCallback? removeUnavailable;
  final Animation<double> zoom;
  final List<ComposerAudienceAgent> agents;
  final List<String> selected;
  final ValueChanged<String> onToggle;

  static const _rowGap = Grid.quarter;

  /// About five rows, then the menu scrolls.
  static const _maxHeight = Grid.xl * 5 + _rowGap * 4 + appMenuInset * 2;

  @override
  Widget build(BuildContext context) {
    final glass = _ComposerGlassScope.of(context);
    final chosen = selected.toSet();
    return TextFieldTapRegion(
      child: Material(
        type: MaterialType.card,
        color: glass ? Colors.transparent : appPopoverColor(context),
        surfaceTintColor: Colors.transparent,
        elevation: glass ? 0 : appPopoverElevation,
        shadowColor: appPopoverShadowColor(context),
        shape: appPopoverShape(context),
        clipBehavior: Clip.hardEdge,
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxHeight: _maxHeight),
          child: Semantics(
            role: SemanticsRole.menu,
            label: 'Agents',
            explicitChildNodes: true,
            child: agents.isEmpty
                ? Padding(
                    padding: const EdgeInsets.all(Grid.xs),
                    child: Text(
                      'No agents available in this chat.',
                      style: context.textTheme.labelLarge?.copyWith(
                        color: context.colors.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView.separated(
                    controller: scroll,
                    shrinkWrap: true,
                    padding: const EdgeInsets.all(appMenuInset),
                    itemCount:
                        agents.length + (removeUnavailable == null ? 0 : 1),
                    separatorBuilder: (context, index) =>
                        const SizedBox(height: _rowGap),
                    itemBuilder: (context, index) {
                      Widget highlight(Widget child) => Semantics(
                        focused: cursor.value == index,
                        child: ColoredBox(
                          color: cursor.value == index
                              ? context.buzz.affordanceFloatingHover
                              : Colors.transparent,
                          child: child,
                        ),
                      );
                      if (index == agents.length) {
                        return highlight(
                          AppMenuRow(
                            label: 'Remove unavailable agents',
                            onTap: removeUnavailable!,
                          ),
                        );
                      }
                      final agent = agents[index];
                      return highlight(
                        AppMenuRow(
                          key: ValueKey('audience-row-${agent.pubkey}'),
                          label: agent.label,
                          selected: chosen.contains(agent.pubkey),
                          useSelectionCheckmark: true,
                          leadingGap: Grid.xxs,
                          leading: _AudienceFace(agent: agent, size: Grid.sm),
                          onTap: () =>
                              _runComposerAction(() => onToggle(agent.pubkey)),
                        ),
                      );
                    },
                  ),
          ),
        ),
      ),
    );
  }
}

/// Zoom the glass and its rows as one surface. The pivot is the avatar's
/// center relative to the menu's bottom left, including the gap below it.
class _AudienceZoom extends StatelessWidget {
  const _AudienceZoom({
    required this.picker,
    required this.pivot,
    required this.child,
  });
  final Offset pivot;
  final _AudiencePicker picker;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: picker.zoom,
    child: child,
    builder: (context, child) {
      final progress = Curves.easeOutCubic.transform(picker.zoom.value);
      return IgnorePointer(
        ignoring: picker.zoom.status == AnimationStatus.reverse,
        child: Transform.scale(
          alignment: Alignment.bottomLeft,
          origin: pivot,
          scale: 0.12 + 0.88 * progress,
          child: Opacity(opacity: (progress * 2).clamp(0.0, 1.0), child: child),
        ),
      );
    },
  );
}
