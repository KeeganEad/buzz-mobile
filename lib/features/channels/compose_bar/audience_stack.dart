part of '../compose_bar.dart';

/// The agents this message goes to, as faces in the composer's tool row.
/// Tapping it opens the agent menu above the composer.
class _AudienceStack extends StatelessWidget {
  const _AudienceStack({
    required this.agents,
    required this.selected,
    required this.onTap,
    required this.enabled,
  });

  /// The chat's agents, for each selected key's face and name.
  final List<ComposerAudienceAgent> agents;

  /// The keys this message goes to, in the order they are shown.
  final List<String> selected;
  final VoidCallback onTap;
  final bool enabled;

  /// A face fills a composer button. Character art sits inset on its
  /// plate, so at icon size it reads smaller than the icons beside it.
  static const _face = Grid.md;

  /// How far each face sits from the one before it.
  static const _step = Grid.sm;

  /// The clear band cut around a face where it covers the next one.
  static const _gap = Grid.quarter;

  /// Faces shown before the rest collapse into a count.
  static const _maxFaces = 3;

  /// The room between the attachment button and the first face.
  static const leadingGap = Grid.half;

  /// The room between the last face and the message field.
  static const trailingGap = Grid.xxs;

  static int _slots(int count) => count > _maxFaces ? _maxFaces + 1 : count;

  /// The width the stack takes for [selectedCount] recipients.
  static double widthFor(int selectedCount) {
    final slots = math.max(1, _slots(selectedCount));
    return _face + _step * (slots - 1);
  }

  @override
  Widget build(BuildContext context) {
    final byKey = {for (final agent in agents) agent.pubkey: agent};
    final faces = [
      for (final key in selected.take(_maxFaces))
        byKey[key] ??
            ComposerAudienceAgent(pubkey: key, label: '', avatarUrl: null),
    ];
    final more = selected.length - faces.length;
    final names = [
      for (final key in selected)
        if (byKey[key]?.label case final label? when label.isNotEmpty) label,
    ];
    final slots = [
      for (final agent in faces) _AudienceFace(agent: agent, size: _face),
      if (more > 0) _AudienceCount(count: more, size: _face),
    ];
    return Semantics(
      button: true,
      enabled: enabled,
      label: names.isEmpty ? 'Choose agents' : 'Agents: ${names.join(', ')}',
      onTap: enabled ? onTap : null,
      excludeSemantics: true,
      child: Tooltip(
        message: 'Choose agents',
        child: GestureDetector(
          key: const ValueKey('composer-audience'),
          behavior: HitTestBehavior.opaque,
          onTap: enabled ? () => _runComposerAction(onTap) : null,
          child: SizedBox(
            width: widthFor(selected.length),
            height: _face,
            child: Center(
              child: slots.isEmpty
                  // No one chosen yet: the bot outline invites a pick.
                  ? Icon(
                      BuzzIcons.bot,
                      size: Grid.sm,
                      color: context.colors.onSurfaceVariant,
                    )
                  : SizedBox(
                      width: _face + _step * (slots.length - 1),
                      height: _face,
                      child: Stack(
                        children: [
                          // The first face sits whole; each later one is cut
                          // back where the face before it overlaps, so the
                          // stack reads on glass as well as on a solid fill.
                          for (var i = slots.length - 1; i >= 0; i--)
                            PositionedDirectional(
                              start: _step * i,
                              top: 0,
                              child: i == 0
                                  ? slots[i]
                                  : ClipPath(
                                      clipper: _AudienceNotch(
                                        step: _step,
                                        gap: _gap,
                                        direction: Directionality.of(context),
                                      ),
                                      child: slots[i],
                                    ),
                            ),
                        ],
                      ),
                    ),
            ),
          ),
        ),
      ),
    );
  }
}

class _AudienceFace extends StatelessWidget {
  const _AudienceFace({required this.agent, required this.size});
  final ComposerAudienceAgent agent;
  final double size;

  @override
  Widget build(BuildContext context) {
    final fallback = Text(
      agent.label.isNotEmpty ? agent.label.characters.first.toUpperCase() : 'A',
      style: messageCaptionTextStyle.copyWith(
        color: context.colors.onPrimaryContainer,
        fontWeight: FontWeight.w600,
      ),
      // The face is a fixed size, so its initial does not grow with text.
      textScaler: TextScaler.noScaling,
    );
    // Every face sits on the agent plate, so cut-out character art reads as
    // contained beside a photo that fills its shape. The plate is drawn here
    // because the shared avatar leaves animated character art bare.
    return DecoratedBox(
      decoration: ShapeDecoration(
        color: context.controlSurface,
        shape: avatarShape(isAgent: true),
      ),
      child: AvatarImage(
        imageUrl: agent.avatarUrl,
        radius: size / 2,
        isAgent: true,
        fallback: fallback,
      ),
    );
  }
}

/// The recipients past the shown faces, in the agent silhouette.
class _AudienceCount extends StatelessWidget {
  const _AudienceCount({required this.count, required this.size});
  final int count;
  final double size;

  @override
  Widget build(BuildContext context) => Container(
    width: size,
    height: size,
    decoration: ShapeDecoration(
      color: context.colors.secondaryContainer,
      shape: avatarShape(isAgent: true),
    ),
    padding: const EdgeInsets.all(Grid.quarter),
    child: FittedBox(
      fit: BoxFit.scaleDown,
      child: Text(
        '+$count',
        style: context.textTheme.labelSmall?.copyWith(
          color: context.colors.onSecondaryContainer,
        ),
        textScaler: TextScaler.noScaling,
      ),
    ),
  );
}

/// Removes the part of a face that the face before it covers, plus [gap].
class _AudienceNotch extends CustomClipper<Path> {
  const _AudienceNotch({
    required this.step,
    required this.gap,
    required this.direction,
  });
  final double step;
  final double gap;
  final TextDirection direction;

  @override
  Path getClip(Size size) {
    final own = Offset.zero & size;
    final before = own
        .shift(Offset(direction == TextDirection.ltr ? -step : step, 0))
        .inflate(gap);
    return Path.combine(
      PathOperation.difference,
      Path()..addRect(own),
      avatarPath(before, isAgent: true),
    );
  }

  @override
  bool shouldReclip(_AudienceNotch old) =>
      step != old.step || gap != old.gap || direction != old.direction;
}
