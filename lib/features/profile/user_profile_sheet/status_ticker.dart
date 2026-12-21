part of '../user_profile_sheet.dart';

class _StatusTicker extends HookConsumerWidget {
  const _StatusTicker({
    required this.newMentions,
    required this.text,
    required this.tags,
  });
  final List<List<String>> tags;
  final List<String> Function(Set<String>) newMentions;
  final String text;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final keys = <String>{};
    var hasMentionTags = false;
    for (final tag in tags) {
      if (tag.isEmpty || (tag.first != 'p' && tag.first != 'mention')) continue;
      hasMentionTags = true;
      if (tag.length >= 2 && isHexPubkey(tag[1])) {
        keys.add(tag[1].toLowerCase());
      }
    }
    final cache = ref.watch(userCacheProvider);
    final names = {for (final key in keys) key: ?cache[key]?.displayName};
    final agents = <String>{};
    if (!hasMentionTags) {
      for (final handle in statusHandles(text)) {
        final match = ref.watch(statusMentionProvider(handle));
        if (match == null || !isHexPubkey(match.pubkey)) continue;
        names[match.pubkey] = handle;
        if (match.isAgent) agents.add(match.pubkey);
      }
    }
    final resolvedKeys = {...keys, ...names.keys};
    useEffect(() {
      // MessageContent owns linked retries. Preload only on a changed
      // mention list so fallback cannot enqueue a second refresh.
      final changed = newMentions(resolvedKeys);
      if (changed.isNotEmpty) {
        unawaited(ref.read(userCacheProvider.notifier).preload(changed));
      }
      return null;
    }, [newMentions, ...resolvedKeys]);
    final reducedMotion = profileReduceMotion(context);
    final line = text.replaceAll(RegExp(r'\s+'), ' ').trim();
    final scroll = useScrollController();
    final copy = useMemoized(GlobalKey.new);
    final distance = useState(0.0);
    final animation = useAnimationController();
    useEffect(() {
      if (distance.value == 0 || reducedMotion) return null;
      final travel = distance.value;
      void move() {
        if (scroll.hasClients) scroll.jumpTo(animation.value * travel);
      }

      animation.addListener(move);
      animation.repeat(
        count: 1,
        period: Duration(milliseconds: (travel / 24 * 1000).round()),
      );
      return () {
        animation.removeListener(move);
        animation.stop();
        animation.value = 0;
        if (scroll.hasClients) scroll.jumpTo(0);
      };
    }, [distance.value, line, reducedMotion]);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 196),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (reducedMotion) {
            return MessageContent(
              content: text,
              tags: tags,
              agentMentionPubkeys: agents,
              mentionNames: names,
              textAlign: TextAlign.center,
            );
          }
          WidgetsBinding.instance.addPostFrameCallback((_) {
            final size = copy.currentContext?.size;
            if (!context.mounted || size == null) return;
            final next = size.width > constraints.maxWidth
                ? size.width + 48
                : 0.0;
            if (next != distance.value) distance.value = next;
          });
          final ticker = SingleChildScrollView(
            controller: scroll,
            physics: const NeverScrollableScrollPhysics(),
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                MessageContent(
                  key: copy,
                  content: line,
                  tags: tags,
                  agentMentionPubkeys: agents,
                  mentionNames: names,
                ),
                if (distance.value > 0) ...[
                  const SizedBox(width: 48),
                  ExcludeSemantics(
                    child: MessageContent(
                      content: line,
                      tags: tags,
                      agentMentionPubkeys: agents,
                      mentionNames: names,
                    ),
                  ),
                ],
              ],
            ),
          );
          if (distance.value == 0) return ticker;
          return ShaderMask(
            blendMode: BlendMode.dstIn,
            shaderCallback: (bounds) {
              final edge = (8 / bounds.width).clamp(0.0, 0.5);
              return LinearGradient(
                colors: const [
                  Colors.transparent,
                  Colors.white,
                  Colors.white,
                  Colors.transparent,
                ],
                stops: [0, edge, 1 - edge, 1],
              ).createShader(bounds);
            },
            child: ticker,
          );
        },
      ),
    );
  }
}

// The two tangent joins come from desktop's 40-point avatar-status-cutout.svg.
