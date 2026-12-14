part of '../channel_detail_page.dart';

class _EmptyMessages extends StatelessWidget {
  const _EmptyMessages();

  @override
  Widget build(BuildContext context) {
    return Center(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            BuzzIcons.messageSquare,
            size: Grid.xl,
            color: context.colors.onSurfaceVariant,
          ),
          const SizedBox(height: Grid.xxs),
          Text(
            'No messages yet',
            style: context.textTheme.bodyLarge?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: Grid.half),
          Text(
            'Be the first to say something!',
            style: context.textTheme.bodySmall?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}

Widget _emptyChannelTimeline(
  BuildContext context, {
  required String channelId,
  required String? welcomeAgent,
  required Widget? hiddenHistory,
  required List<TypingEntry> displayedTyping,
  required Set<String> workingAgents,
  required double appBarTitleContentHeight,
  required Widget Function(Widget Function(double)) withTimelineInset,
}) {
  final typing = displayedTyping.isEmpty
      ? null
      : InlineAgentTyping(
          channelId: channelId,
          entries: displayedTyping,
          knownAgents: workingAgents,
        );
  if (welcomeAgent != null) {
    return withTimelineInset(
      (bottom) => SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          Grid.gutter,
          _conversationHeaderHeight(
                context,
                titleContentHeight: appBarTitleContentHeight,
              ) +
              Grid.md,
          Grid.gutter,
          bottom + Grid.md,
        ),
        child: Column(
          children: [
            BestieWelcome(agent: welcomeAgent),
            ?hiddenHistory,
            ?typing,
          ],
        ),
      ),
    );
  }

  final activity = TypingMotionPreview.enabled
      ? TypingMotionPreview(channelId: channelId)
      : typing;
  if (activity == null) return hiddenHistory ?? const _EmptyMessages();
  return Align(
    alignment: Alignment.bottomCenter,
    child: withTimelineInset(
      (bottom) => Padding(
        padding: EdgeInsets.fromLTRB(
          messageListHorizontalGutter,
          0,
          messageListHorizontalGutter,
          bottom,
        ),
        child: _aboveHiddenHistory(hiddenHistory, activity),
      ),
    ),
  );
}
