part of '../message_content.dart';

/// A single inline destination. Its icon and label occupy their own layout
/// box so the accessibility bounds of a wrapped link cannot cover its neighbor.
class _MessagePermalink extends ConsumerWidget {
  const _MessagePermalink({
    super.key,
    required this.url,
    required this.link,
    required this.knownName,
    required this.style,
    required this.highlightColor,
    required this.onOpen,
    required this.onShowActions,
  });

  final String url;
  final MessageDeepLink link;
  final String? knownName;
  final TextStyle style;
  final Color highlightColor;
  final VoidCallback onOpen;
  final VoidCallback onShowActions;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final label = ref.watch(
      linkedMessageLabelProvider((
        link: link,
        knownName: knownName,
        cacheOnly: false,
      )),
    );
    return Semantics(
      container: true,
      excludeSemantics: true,
      link: true,
      label: 'Open message: $label',
      onTap: onOpen,
      onLongPress: onShowActions,
      child: _LinkLongPress(
        url: url,
        onOpen: onOpen,
        highlightColor: highlightColor,
        child: GestureDetector(
          behavior: HitTestBehavior.opaque,
          onTap: onOpen,
          child: Row(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.baseline,
            textBaseline: TextBaseline.alphabetic,
            children: [
              Icon(
                BuzzIcons.messageSquareText,
                size: style.fontSize,
                color: style.color,
              ),
              const SizedBox(width: Grid.half),
              Flexible(child: Text(label, style: style)),
            ],
          ),
        ),
      ),
    );
  }
}
