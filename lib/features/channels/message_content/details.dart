part of '../message_content.dart';

bool isDetailsMessage(List<List<String>> tags) => tags.any(
  (tag) => tag.length >= 2 && tag.first == 'audience' && tag[1] == 'details',
);

// Decided: show the heading and whole opening paragraph, as on desktop.
// The send tool already limits that brief to 50 words.
// The splitter looks ahead from every blank line. Bound that work even
// for messages with thousands of empty lines between a caption and a photo.
String? _detailsBrief(String content) {
  final source = content.trim();
  final lines = LineSplitter.split(source);
  var blanks = 0;
  for (final line in lines) {
    blanks = line.trim().isEmpty ? blanks + 1 : 0;
    if (blanks > 64) return null;
  }
  if (!MarkdownDefinitions.collect(source).isEmpty) return null;
  final first = lines.firstOrNull;
  if (first == null) return null;
  final heading = isHeading(first) != null;
  final body = heading ? source.substring(first.length) : source;
  final blocks = splitStreamSegments(body);
  if (blocks.length < 2) return null;
  if (blocks.first.startsWith('<!--') &&
      Plusparse.parse(blocks.first).children.isEmpty) {
    return null;
  }
  return heading ? '$first\n\n${blocks.first}' : blocks.first;
}

class _DetailsBody extends HookWidget {
  const _DetailsBody({
    super.key,
    required this.id,
    required this.ink,
    required this.content,
    required this.initiallyOpen,
    required this.builder,
  });

  final String id;
  final Color ink;
  final String content;
  final bool initiallyOpen;
  final Widget Function(String) builder;

  @override
  Widget build(BuildContext context) {
    final brief = useMemoized(() => _detailsBrief(content), [content]);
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

    final current = SizedBox(
      width: brief == null ? null : double.infinity,
      child: builder(expanded || brief == null ? content : brief),
    );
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
        if (brief != null)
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
                        child: const Icon(BuzzIcons.chevronDown, size: Grid.xs),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}
