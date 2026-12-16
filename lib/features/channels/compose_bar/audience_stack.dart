part of '../compose_bar.dart';

/// The agents this message goes to, as faces in the composer's tool row.
/// Tapping it opens the agent menu above the composer.
class _AudienceStack extends HookWidget {
  const _AudienceStack({
    required this.agents,
    required this.selected,
    required this.chatPortrait,
    required this.onTap,
    required this.enabled,
    required this.reducedMotion,
  });

  /// The chat's agents, for each selected key's face and name.
  final List<ComposerAudienceAgent> agents;

  /// The keys this message goes to, in the order they are shown.
  final List<String> selected;
  final ComposerAudienceAgent? chatPortrait;
  final VoidCallback onTap;
  final bool enabled;
  final bool reducedMotion;

  /// Keep the visual plate independent of the composer tap target.
  static const _face = 26.0;
  static const _target = Grid.md;

  /// How far each face sits from the one before it.
  static const _step = 20.0;

  /// The clear band cut around a face where it covers the next one.
  static const _gap = Grid.quarter;

  /// Faces shown before the rest collapse into a count.
  static const _maxFaces = 3;

  /// The room between the last face and the message field.
  static const trailingGap = Grid.xxs;

  static int _slots(int count) => count > _maxFaces ? _maxFaces + 1 : count;

  /// The width the stack takes for [selectedCount] recipients.
  static double widthFor(int selectedCount) {
    return _target + _step * (math.max(1, _slots(selectedCount)) - 1);
  }

  @override
  Widget build(BuildContext context) {
    final byKey = {for (final agent in agents) agent.pubkey: agent};
    final faces = [
      if (selected.isEmpty && chatPortrait != null) chatPortrait!,
      for (final key in selected.take(_maxFaces))
        byKey[key] ?? ComposerAudienceAgent(pubkey: key, label: ''),
    ];
    final more = selected.length - faces.length;
    final names = [
      for (final key in selected)
        if (byKey[key]?.label case final label? when label.isNotEmpty) label,
    ];
    final slots = <Object, Widget>{
      for (final agent in faces)
        agent.pubkey: _AudienceFace(agent: agent, size: _face),
      if (more > 0) #overflow: _AudienceCount(count: more, size: _face),
      if (faces.isEmpty)
        #empty: Icon(
          BuzzIcons.bot,
          size: Grid.sm,
          color: context.colors.onSurfaceVariant,
        ),
    };
    // Keep outgoing faces mounted only through their exit. Key by agent so a
    // new selection never restarts the animation of the remaining faces.
    final retained = useRef(<Object, ({int index, Widget face})>{}).value;
    final revision = useState(0);
    if (reducedMotion) retained.clear();
    for (final (index, key) in slots.keys.indexed) {
      retained[key] = (index: index, face: slots[key]!);
    }
    final entries = retained.entries.toList()
      ..sort((a, b) => b.value.index.compareTo(a.value.index));
    final duration = reducedMotion
        ? Duration.zero
        : const Duration(milliseconds: 220);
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
            height: _target,
            child: Stack(
              clipBehavior: Clip.none,
              children: [
                for (final entry in entries)
                  AnimatedPositionedDirectional(
                    key: ValueKey(entry.key),
                    duration: duration,
                    curve: Curves.easeInOutCubic,
                    start: (_target - _face) / 2 + entry.value.index * _step,
                    top: (_target - _face) / 2,
                    width: _face,
                    height: _face,
                    child: TweenAnimationBuilder<double>(
                      duration: duration,
                      curve: Curves.easeInOut,
                      tween: Tween(
                        begin: reducedMotion ? 1.0 : 0.0,
                        end: slots.containsKey(entry.key) ? 1.0 : 0.0,
                      ),
                      onEnd: () {
                        if (!slots.containsKey(entry.key) && context.mounted) {
                          retained.remove(entry.key);
                          revision.value++;
                        }
                      },
                      builder: (context, value, face) => Opacity(
                        opacity: value,
                        child: Transform.scale(
                          scale: 0.65 + 0.35 * value,
                          child: face,
                        ),
                      ),
                      child: entry.value.index == 0
                          ? entry.value.face
                          : ClipPath(
                              clipper: _AudienceNotch(
                                step: _step,
                                gap: _gap,
                                direction: Directionality.of(context),
                              ),
                              child: entry.value.face,
                            ),
                    ),
                  ),
              ],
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
