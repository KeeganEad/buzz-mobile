part of '../message_content.dart';

bool isDetailsMessage(List<List<String>> tags) => tags.any(
  (tag) => tag.length >= 2 && tag.first == 'audience' && tag[1] == 'details',
);

const _briefLines = 4;
// Bound the preview even if the first paragraph has no line breaks.
const _previewLimit = 1000;
// A comment can run past the bounded prefix, including across blank lines.
final _previewComment = RegExp(r'<!--.*?(?:-->|$)', dotAll: true);
final _leadingHeading = RegExp(r'^(#{1,6})[ \t]+[^\n]+\n\s*');

class _DetailsBody extends HookConsumerWidget {
  const _DetailsBody({
    super.key,
    required this.id,
    required this.ink,
    required this.content,
    required this.initiallyOpen,
    required this.style,
    required this.mentionNames,
    required this.mentionLabels,
    required this.mentionBindings,
    required this.edited,
    required this.child,
  });

  final String id;
  final Color ink;
  final String content;
  final bool initiallyOpen;
  final TextStyle style;
  final Map<String, String> mentionNames;
  final Map<String, String> mentionLabels;
  final Map<String, Set<String>> mentionBindings;
  final bool edited;
  final Widget child;

  String plain(
    String source,
    Map<String, String> labels, {
    Map<String, int>? offsets,
  }) {
    final text = StringBuffer();
    for (final piece in messagePreviewPieces(
      source,
      maxLines: _briefLines,
      links: true,
      mentionNames: mentionNames,
      mentionLabels: labels,
      mentionBindings: mentionBindings,
    )) {
      if (piece is PreviewMention) {
        offsets?.putIfAbsent(piece.pubkey, () => text.length);
      }
      text.write(switch (piece) {
        PreviewText(:final text) => text,
        PreviewMention(:final label) => '@$label',
        PreviewChannel(:final name) => '#$name',
        PreviewEmoji(:final shortcode) => ':$shortcode:',
        PreviewLink(:final label) => label,
        PreviewMessageLink() => 'Message',
        PreviewMedia(:final kind) => switch (kind) {
          MessageMediaKind.image => 'Image',
          MessageMediaKind.video => 'Video',
          MessageMediaKind.audio => 'Audio',
        },
      });
    }
    return text.toString();
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final storage = PageStorage.maybeOf(context);
    final key = ('message-details', id);
    final choice = useState<bool?>(
      storage?.readState(context, identifier: key) as bool?,
    );
    final opened = useRef(initiallyOpen);
    opened.value |= initiallyOpen;
    final expanded = choice.value ?? opened.value;

    final duration = reduceMotionOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 200);
    void toggle() {
      choice.value = !expanded;
      storage?.writeState(context, !expanded, identifier: key);
    }

    // The first paragraph is the brief. Leave Markdown, media and actions
    // together in one document when the reader opens it.
    final end = content.length > _previewLimit
        ? previewCutNear(content, _previewLimit)
        : content.length;
    final cut = end < content.length;
    // The preview helper cuts before a link too long to keep intact.
    final prefix = content.substring(0, end).trim();
    final source = cut && prefix.isEmpty
        ? 'Link'
        : prefix.replaceAll(_previewComment, ' ').trim();
    final heading = _leadingHeading.firstMatch(source);
    final body = source.substring(heading?.end ?? 0);
    final split = body.indexOf(RegExp(r'\n[ \t\r]*\n'));
    final opening = split < 0 ? body : body.substring(0, split);
    // Identity links name their own keys. Resolve just the preview's links
    // for display without turning them into bindings for plain mentions.
    final title = heading?[0]?.trim();
    final channel = IdentityLinkChannel.of(context);
    // Like a mounted identity pill, leave retries to the cache. Widening
    // the preview can still reveal a key for the first time.
    final requested = useMemoized(() => <String>{}, [channel, id]);
    final titleKeys = channel != null && title != null
        ? messagePreviewIdentityKeys(title, maxLines: 1)
        : const <String>{};
    final linkedPubkeys = {
      ...titleKeys,
      if (channel != null)
        ...messagePreviewIdentityKeys(opening, maxLines: _briefLines),
    };
    // Measure with cached names. Request missing profiles only after wrapping
    // tells us which links actually appear in the folded text.
    final labels = {...mentionLabels};
    for (final key in linkedPubkeys) {
      final name = ref.watch(
        channelIdentityNamesProvider(
          channel!,
        ).select((names) => names.hasName(key) ? names.labelFor(key) : null),
      );
      if (name != null) labels[key] = name;
    }
    final offsets = <String, int>{};
    final brief = plain(opening, labels, offsets: offsets);
    final textStyle = DefaultTextStyle.of(
      context,
    ).style.merge(style).copyWith(color: ink);
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    return LayoutBuilder(
      builder: (context, constraints) {
        final painter = TextPainter(
          text: TextSpan(text: brief, style: textStyle),
          textScaler: scaler,
          textDirection: direction,
          maxLines: _briefLines,
        )..layout(maxWidth: constraints.maxWidth);
        final overflow = painter.didExceedMaxLines;
        // Truncate the actual text so semantics and visible text agree.
        var visible = brief;
        if (overflow) {
          final last = painter.computeLineMetrics().last;
          final position = painter.getPositionForOffset(
            Offset(last.left + last.width / 2, last.baseline),
          );
          visible = brief
              .substring(0, painter.getLineBoundary(position).end)
              .trimRight();
        }
        painter.dispose();
        final more = cut || split >= 0 || overflow;
        if (!expanded && more && linkedPubkeys.isNotEmpty) {
          requestLinkedProfiles(ref, [
            for (final key in linkedPubkeys)
              if ((titleKeys.contains(key) ||
                      (offsets[key] ?? visible.length) < visible.length) &&
                  requested.add(key))
                key,
          ]);
        }
        final preview = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (heading != null)
              Semantics(
                headingLevel: heading[1]!.length,
                child: Text(
                  plain(title!, labels),
                  style: textStyle.copyWith(fontWeight: FontWeight.bold),
                ),
              ),
            Text(visible, style: textStyle),
            if (edited) Text(editedMarkerText, style: textStyle),
          ],
        );
        // The toggle already fills the row. Animate only the height so a
        // wider Markdown heading isn't clipped sideways during expansion.
        final current = more
            ? SizedBox(
                width: double.infinity,
                child: expanded ? child : preview,
              )
            : child;
        return Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (duration == Duration.zero)
              KeyedSubtree(
                key: const ValueKey('message-text-bubble-0'),
                child: current,
              )
            else
              AnimatedSize(
                key: const ValueKey('message-text-bubble-0'),
                alignment: Alignment.topLeft,
                duration: duration,
                curve: Curves.easeOut,
                child: current,
              ),
            if (more)
              MergeSemantics(
                child: Semantics(
                  expanded: expanded,
                  child: SizedBox(
                    width: double.infinity,
                    child: TextButton(
                      style: TextButton.styleFrom(
                        foregroundColor: ink,
                        alignment: Alignment.bottomCenter,
                        padding: const EdgeInsets.only(
                          bottom: Grid.xs - messageBubbleVerticalInset,
                        ),
                      ),
                      onPressed: toggle,
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Flexible(
                            child: Text(expanded ? 'Show less' : 'Show more'),
                          ),
                          const SizedBox(width: Grid.half),
                          AnimatedRotation(
                            key: const ValueKey('details-expand-arrow'),
                            turns: expanded ? .5 : 0,
                            duration: duration,
                            child: const Icon(
                              BuzzIcons.chevronDown,
                              size: Grid.xs,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }
}
