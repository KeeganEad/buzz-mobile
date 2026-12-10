part of '../thread_detail_page.dart';

FrostedAppBar _threadAppBar(
  BuildContext context,
  WidgetRef ref,
  Channel? channel,
  String? currentPubkey,
) {
  final channelDisplayName = channel == null
      ? ''
      : channel.isDm
      ? ref.watch(
          identityNameSourcesProvider.select(
            (names) => resolveDmChannelDisplayLabel(
              channel,
              currentPubkey: currentPubkey,
              names: names,
            ),
          ),
        )
      : channel.name;
  final usesNativeIosGlassBackButton =
      Navigator.canPop(context) &&
      Theme.of(context).platform == TargetPlatform.iOS;

  return FrostedAppBar(
    horizontalInset: Theme.of(context).platform == TargetPlatform.android
        ? Grid.gutter
        : Grid.xxs,
    bottomHeight: conversationNavigationBottomPadding(context),
    nativePaneSoftEdge: true,
    alignWithStatusRegion: true,
    alwaysFrosted: true,
    nativeViewSuppressed: messageActionBackdropActive,
    nativeTitle: 'Thread',
    nativeSubtitle: channelDisplayName,
    leading: usesNativeIosGlassBackButton
        ? IosGlassNavigationButton(
            key: const ValueKey('thread-ios-glass-back'),
            icon: IosGlassNavigationIcon.back,
            semanticLabel: 'Back',
            onPressed: () => Navigator.of(context).maybePop(),
            width: iosGlassChannelHeaderLeadingWidth,
            buttonCenterX: iosGlassChannelHeaderButtonCenterX,
            nativeViewSuppressed: messageActionBackdropActive,
          )
        : null,
    iconColor: context.colors.primary,
    // "Thread" over the conversation it belongs to, centered and apart from
    // Back, matching the native iOS header.
    centerTitle: true,
    title: ConstrainedBox(
      constraints: BoxConstraints(
        maxWidth: conversationTitleMaxWidth(MediaQuery.sizeOf(context).width),
      ),
      child: _ThreadHeaderTitle(subtitle: channelDisplayName),
    ),
  );
}

/// The thread header's static title. It reads as "Thread", as before; the
/// conversation name beneath it is visual only.
class _ThreadHeaderTitle extends StatelessWidget {
  const _ThreadHeaderTitle({required this.subtitle});

  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final titleStyle = context.textTheme.titleSmall?.copyWith(
      color: context.colors.onSurface,
      fontWeight: FontWeight.w600,
    );
    final subtitleStyle = context.textTheme.bodySmall?.copyWith(
      color: context.colors.onSurfaceVariant,
    );
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: Grid.xxs),
      // At large text sizes a header can't fit both lines; the title stays
      // and the second line steps aside.
      child: LayoutBuilder(
        builder: (context, constraints) {
          final scaler = MediaQuery.textScalerOf(context);
          double lineHeight(TextStyle? style) =>
              scaler.scale(style?.fontSize ?? 14) * (style?.height ?? 1.2);
          // A little slack covers a fallback glyph, such as an emoji,
          // standing taller than the font's own line.
          final showSubtitle =
              subtitle.isNotEmpty &&
              lineHeight(titleStyle) + lineHeight(subtitleStyle) + Grid.half <=
                  constraints.maxHeight;
          return Column(
            mainAxisSize: MainAxisSize.min,
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Text(
                'Thread',
                key: const ValueKey('thread-app-bar-title'),
                textAlign: TextAlign.center,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: titleStyle,
              ),
              if (showSubtitle)
                ExcludeSemantics(
                  child: Text(
                    subtitle,
                    key: const ValueKey('thread-app-bar-channel'),
                    textAlign: TextAlign.center,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: subtitleStyle,
                  ),
                ),
            ],
          );
        },
      ),
    );
  }
}

double _threadHeaderHeight(BuildContext context) => frostedAppBarHeight(
  context,
  bottomHeight: conversationNavigationBottomPadding(context),
  alignWithStatusRegion: true,
);
