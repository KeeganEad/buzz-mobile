part of '../home_launcher.dart';

final _briefingSurface = darkColorScheme.surfaceContainerLow;

/// The briefing covers Messages until the user pulls in from the leading edge.
class HomeBriefingRoute extends CupertinoPageRoute<void> {
  HomeBriefingRoute({
    required this.initial,
    required this.reducedMotion,
    required ValueChanged<HomeCommand> onNavigate,
  }) : super(
         allowSnapshotting: false,
         builder: (_) => IosCompositionLayer(
           color: _briefingSurface,
           child: HomeLauncher(onNavigate: onNavigate),
         ),
       );

  final bool initial;
  final bool reducedMotion;

  @override
  Duration get transitionDuration =>
      initial || reducedMotion ? Duration.zero : super.transitionDuration;

  @override
  Duration get reverseTransitionDuration => reducedMotion
      ? Duration.zero
      : CupertinoRouteTransitionMixin.kTransitionDuration;
}

class HomeBriefing extends ConsumerWidget {
  const HomeBriefing({this.onMessages, this.voiceRaised = false, super.key});

  final bool voiceRaised;

  final VoidCallback? onMessages;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final brief = ref.watch(networkBriefProvider);
    final briefing = brief.isReloading ? null : brief.value;
    final channels = ref.watch(channelsProvider).asData?.value ?? const [];
    final names = {
      for (final channel in channels)
        if (!channel.isDm && channel.name.isNotEmpty) channel.id: channel.name,
    };
    final viewer = ref.watch(myPubkeyProvider);
    final name = ref.watch(
      userCacheProvider.select((cache) => cache[viewer]?.displayName?.trim()),
    );
    final community = ref.watch(activeCommunityProvider).asData?.value?.name;
    final date = MaterialLocalizations.of(
      context,
    ).formatMediumDate(briefing?.date ?? clock.now().toLocal());
    final title = name == null || name.isEmpty ? 'Buzzzup!' : 'Buzzzup $name!';
    final theme = AppTheme.dark();
    final type = theme.textTheme;
    final muted = theme.colorScheme.onSurfaceVariant;
    final accent = chatColorChoices[1].dark;
    final reduce = MediaQuery.disableAnimationsOf(context);
    final summary = switch (briefing) {
      final value? => _briefText(
        value,
        names,
        highlight: type.titleMedium!.copyWith(color: accent),
      ),
      _ when brief.isLoading => const TextSpan(text: 'Checking the network…'),
      _ when brief.hasError => const TextSpan(
        text: 'Couldn’t load the network briefing.',
      ),
      _ => const TextSpan(
        text: 'Connect to a Buzz community for its network briefing.',
      ),
    };
    final header = SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.fromLTRB(Grid.sm, Grid.md, Grid.sm, Grid.xs),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            [date, ?community].join('  ·  '),
            style: type.labelMedium!.copyWith(color: muted),
          ),
          const SizedBox(height: Grid.xxs),
          Semantics(
            header: true,
            child: HomeReveal(
              key: ValueKey(title),
              child: Text(title, style: type.headlineLarge),
            ),
          ),
          const SizedBox(height: Grid.sm),
          HomeReveal(
            key: ValueKey(summary.toPlainText()),
            child: Text.rich(
              summary,
              style: type.titleMedium!.copyWith(color: muted),
            ),
          ),
          if (brief.hasError && !brief.isLoading)
            Align(
              alignment: Alignment.centerLeft,
              child: TextButton(
                onPressed: () => ref.invalidate(networkBriefProvider),
                child: const Text('Retry'),
              ),
            ),
        ],
      ),
    );
    final camera = ref.watch(_gardenCamera);
    final meadow = RepaintBoundary(
      child: TweenAnimationBuilder<double>(
        tween: Tween(
          begin: 0,
          end: BuzzMeadow.density(briefing?.messages ?? 0),
        ),
        duration: reduce ? Duration.zero : const Duration(milliseconds: 850),
        curve: Curves.easeOutCubic,
        builder: (context, bloom, _) => CustomPaint(
          painter: BuzzMeadow(
            bloom: bloom,
            accent: accent,
            camera: reduce ? null : camera,
          ),
        ),
      ),
    );
    final dockSpace = Grid.xxxl + MediaQuery.paddingOf(context).bottom;
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Theme(
        data: theme,
        child: Scaffold(
          backgroundColor: _briefingSurface,
          body: Stack(
            fit: StackFit.expand,
            children: [
              SafeArea(
                bottom: false,
                child: LayoutBuilder(
                  builder: (_, box) {
                    final available = (box.maxHeight - dockSpace).clamp(
                      0.0,
                      box.maxHeight,
                    );
                    // The same plants stay in place when the briefing gives way
                    // to the conversation. Keep the reader's scroll offset too.
                    return Stack(
                      alignment: Alignment.topCenter,
                      children: [
                        Positioned.fill(
                          top: available * homeGardenStart,
                          child: meadow,
                        ),
                        ExcludeFocus(
                          excluding: voiceRaised,
                          child: AnimatedOpacity(
                            duration: reduce
                                ? Duration.zero
                                : const Duration(milliseconds: 100),
                            curve: Curves.easeOut,
                            opacity: voiceRaised ? 0 : 1,
                            child: ColoredBox(
                              color: _briefingSurface,
                              child: ConstrainedBox(
                                constraints: BoxConstraints(
                                  maxWidth: 600,
                                  maxHeight: available,
                                ),
                                child: header,
                              ),
                            ),
                          ),
                        ),
                      ],
                    );
                  },
                ),
              ),
              if (!voiceRaised && onMessages != null)
                Align(
                  alignment: Alignment.centerLeft,
                  child: IconButton(
                    tooltip: 'Open Messages',
                    onPressed: onMessages,
                    icon: const Icon(BuzzIcons.chevronRight, size: Grid.xs),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }
}

String _summary(NetworkBrief brief, Map<String, String> names) {
  return _briefText(brief, names).toPlainText();
}

TextSpan _briefText(
  NetworkBrief brief,
  Map<String, String> names, {
  TextStyle? highlight,
}) {
  if (brief.messages == 0) {
    return const TextSpan(text: 'Quiet in the hive today.');
  }
  final qualifier = brief.capped ? 'at least ' : '';
  final messages =
      '${brief.messages} ${brief.messages == 1 ? 'message' : 'messages'}';
  final conversations =
      '${brief.channels.length} ${brief.channels.length == 1 ? 'conversation' : 'conversations'}';
  final people =
      '${brief.authors} ${brief.authors == 1 ? 'person or agent' : 'people and agents'}';
  final highest = brief.channels.values.fold(0, (a, b) => a > b ? a : b);
  final channel = brief.channels.entries
      .where((entry) => entry.value == highest && names.containsKey(entry.key))
      .firstOrNull;
  return TextSpan(
    text:
        '$people sent $qualifier$messages across $conversations since midnight.',
    children: [
      if (channel != null) ...[
        TextSpan(text: ' #${names[channel.key]}', style: highlight),
        TextSpan(
          text: brief.capped ? ' was busiest in this sample.' : ' was busiest.',
        ),
      ],
      if (brief.mentions == 1)
        const TextSpan(text: ' You were mentioned once.'),
      if (brief.mentions > 1)
        TextSpan(text: ' You were mentioned ${brief.mentions} times.'),
    ],
  );
}
