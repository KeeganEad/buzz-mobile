part of '../compose_bar.dart';

/// The chat's agents as a menu above the composer, where the `@` chooser
/// sits. A tap adds or removes that agent and the menu stays open; a
/// checkmark shows each selected agent.
class _AudiencePicker extends StatelessWidget {
  const _AudiencePicker({
    super.key,
    required this.source,
    required this.zoom,
    required this.agents,
    required this.selected,
    required this.onToggle,
  });

  final GlobalKey source;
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
                      'No agents in this chat.',
                      style: context.textTheme.labelLarge?.copyWith(
                        color: context.colors.onSurfaceVariant,
                      ),
                    ),
                  )
                : ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.all(appMenuInset),
                    itemCount: agents.length,
                    separatorBuilder: (context, index) =>
                        const SizedBox(height: _rowGap),
                    itemBuilder: (context, index) {
                      final agent = agents[index];
                      return AppMenuRow(
                        key: ValueKey('audience-row-${agent.pubkey}'),
                        label: agent.label,
                        selected: chosen.contains(agent.pubkey),
                        showSelectedFill: false,
                        leadingGap: Grid.xxs,
                        trailing: chosen.contains(agent.pubkey)
                            ? const Icon(BuzzIcons.check)
                            : null,
                        leading: _AudienceFace(agent: agent, size: Grid.sm),
                        onTap: () =>
                            _runComposerAction(() => onToggle(agent.pubkey)),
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
