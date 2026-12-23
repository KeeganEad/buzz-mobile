part of '../catch_up_page.dart';

class _DmHeading extends StatelessWidget {
  const _DmHeading({
    required this.item,
    required this.style,
    required this.enlarged,
  });

  final CatchUpEntry item;
  final TextStyle style;
  final bool enlarged;
  static const prefix = 'DM with';

  @override
  Widget build(BuildContext context) {
    final channel = item.channel;
    final fallback = item.source.startsWith('$prefix ')
        ? item.source.substring(prefix.length + 1)
        : item.source;
    if (!isGenericDmChannelName(channel.name) ||
        channel.participantPubkeys.length <= 2) {
      return _heading([fallback]);
    }
    return _VisibleHomeValue<List<String>>(
      initial: const [],
      equals: listEquals,
      read: (ref) {
        final peers = ref.watch(inboxDmLabelsProvider(channel));
        // A restored card may precede the live directory.
        return peers.isNotEmpty &&
                formatDmParticipantDisplayName(peers.toSet().toList()) ==
                    fallback
            ? peers
            : const [];
      },
      builder: (labels) {
        if (labels.isNotEmpty) return _heading(labels);
        // Only the formatter's trailing count is separable. Names may contain commas.
        final suffix = RegExp(r', \+[0-9]+ more$').firstMatch(fallback);
        return suffix == null
            ? _heading([fallback])
            : _heading([
                fallback.substring(0, suffix.start),
              ], savedSuffix: suffix[0]!);
      },
    );
  }

  Widget _heading(List<String> labels, {String savedSuffix = ''}) {
    final names = labels.join(', ');
    final nameStyle = style.copyWith(fontWeight: FontWeight.w600);
    return Semantics(
      label: '$prefix $names$savedSuffix',
      excludeSemantics: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(prefix, style: style),
          LayoutBuilder(
            builder: (context, constraints) => _fitNames(
              context,
              constraints.maxWidth,
              labels,
              nameStyle,
              savedSuffix,
            ),
          ),
        ],
      ),
    );
  }

  // Try at most five names, matching the portrait limit. Reserve the
  // count before measuring so an ellipsis never swallows it.
  Widget _fitNames(
    BuildContext context,
    double width,
    List<String> labels,
    TextStyle base,
    String savedSuffix,
  ) {
    final painter = TextPainter(
      textDirection: Directionality.of(context),
      // Fit at the default scale before applying accessibility scaling.
      // Otherwise increasing text size can shrink a short name.
      textScaler: enlarged
          ? TextScaler.noScaling
          : MediaQuery.textScalerOf(context),
      maxLines: 1,
    );
    try {
      for (var count = math.min(5, labels.length); count > 0; count--) {
        final names = labels.take(count).join(', ');
        final suffix = count == labels.length
            ? savedSuffix
            : ' +${labels.length - count} more';
        bool fits(int size) {
          painter.text = TextSpan(
            text: '$names$suffix',
            style: base.copyWith(fontSize: size.toDouble()),
          );
          painter.layout(maxWidth: width);
          return !painter.didExceedMaxLines;
        }

        var low = 16;
        var high = 26;
        if (!fits(low) && count > 1) continue;
        while (low < high) {
          final mid = (low + high + 1) ~/ 2;
          if (fits(mid)) {
            low = mid;
          } else {
            high = mid - 1;
          }
        }
        final textStyle = base.copyWith(fontSize: low.toDouble());
        if (enlarged) return Text('$names$suffix', style: textStyle);
        return Row(
          children: [
            Flexible(
              child: Text(
                names,
                style: textStyle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (suffix.isNotEmpty)
              ConstrainedBox(
                constraints: BoxConstraints(maxWidth: width),
                child: Text(
                  suffix,
                  style: textStyle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
          ],
        );
      }
      return const SizedBox.shrink();
    } finally {
      painter.dispose();
    }
  }
}
