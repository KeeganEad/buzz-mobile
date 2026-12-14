part of '../compose_bar.dart';

/// The chat's agents as a menu above the composer, where the `@` chooser
/// sits. A tap adds or removes that agent and the menu stays open; a
/// selected agent's row is filled.
class _AudiencePicker extends StatelessWidget {
  const _AudiencePicker({
    required this.agents,
    required this.selected,
    required this.onToggle,
  });

  final List<ComposerAudienceAgent> agents;
  final List<String> selected;
  final ValueChanged<String> onToggle;

  /// Keeps neighbouring selected rows reading as separate fills.
  static const _rowGap = Grid.quarter;

  /// About five rows, then the menu scrolls.
  static const _maxHeight = Grid.xl * 5 + _rowGap * 4 + appMenuInset * 2;

  @override
  Widget build(BuildContext context) {
    final glass = _ComposerGlassScope.of(context);
    final chosen = selected.toSet();
    return Material(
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
                      leading: _AudienceFace(agent: agent, size: Grid.sm),
                      onTap: () =>
                          _runComposerAction(() => onToggle(agent.pubkey)),
                    );
                  },
                ),
        ),
      ),
    );
  }
}
