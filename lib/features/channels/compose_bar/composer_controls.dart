part of '../compose_bar.dart';

const _composerRowGap = 4.0;

/// Actions share the composer surface with the message field: iOS glass,
/// or Android's solid fill with its Flutter send button.
class _ComposerControls extends StatelessWidget {
  const _ComposerControls({
    required this.isExpanded,
    required this.expansion,
    required this.dictationTurns,
    required this.reducedMotion,
    required this.child,
    required this.draft,
    required this.showSend,
    required this.onSend,
    required this.isSending,
    required this.hasAttachments,
    required this.textStyle,
    required this.onEmoji,
    this.audienceSlot,
    required this.enabled,
    required this.onAttachments,
    required this.attachmentSurface,
    required this.onVoiceNote,
  });
  final _AttachmentSurface attachmentSurface;
  final Widget child;
  final String draft;
  final bool showSend;
  final bool isSending;
  final VoidCallback? onSend;
  final bool hasAttachments;
  final bool isExpanded;
  final double expansion;
  final TextStyle textStyle;
  final VoidCallback onEmoji;

  /// The expanded Solo composer shows recipients beside the emoji button.
  final ({Widget stack, double width})? audienceSlot;
  final Animation<double> dictationTurns;
  final bool reducedMotion;
  final bool enabled;
  final ValueChanged<BuildContext> onAttachments;
  final VoidCallback onVoiceNote;

  @override
  Widget build(BuildContext context) => TextFieldTapRegion(
    child: LayoutBuilder(
      builder: (context, constraints) {
        final transitionDuration = reducedMotion
            ? Duration.zero
            : const Duration(milliseconds: 160);
        const buttonWidth = 32.0;
        // The smile outline sits 6 pt inside its button. Send fills its circle.
        const leadingStep = buttonWidth + Grid.xxs;
        const trailingStep = leadingStep + 6;
        // The 26 pt plate extends 5 pt farther than the plus on either side.
        const audienceLeft = 2 * leadingStep + 5;
        final leading = switch (audienceSlot) {
          null => leadingStep + buttonWidth + 2,
          final slot => audienceLeft + slot.width + _AudienceStack.trailingGap,
        };
        // Android has no device transcription backend yet, so no Dictate.
        final showDictate = defaultTargetPlatform == TargetPlatform.iOS;
        final trailingButtons = (showDictate ? 1 : 0) + (showSend ? 1 : 0);
        final trailing = trailingButtons == 0
            ? 0.0
            : buttonWidth + 2 + (trailingButtons - 1) * trailingStep;
        final fieldWidth = constraints.maxWidth;
        final inlineWidth = math.max(
          0.0,
          fieldWidth - leading - trailing - Grid.half * 2,
        );
        return HookBuilder(
          builder: (context) {
            final direction = Directionality.of(context);
            final scaler = MediaQuery.textScalerOf(context);
            final wraps = useMemoized(
              () =>
                  hasAttachments ||
                  _draftWraps(draft, inlineWidth, direction, scaler, textStyle),
              [
                hasAttachments,
                draft,
                inlineWidth,
                direction,
                scaler,
                textStyle,
              ],
            );
            // An Android landscape keyboard leaves room for one composer row,
            // so a focused draft stays inline there until it wraps.
            final inlineWhileFocused =
                defaultTargetPlatform == TargetPlatform.android &&
                MediaQuery.orientationOf(context) == Orientation.landscape;
            final rowProgress = wraps
                ? 1.0
                : inlineWhileFocused
                ? 0.0
                : expansion;
            final stacked =
                rowProgress > 0 || (isExpanded && !inlineWhileFocused);
            final field = Padding(
              key: useMemoized(() => GlobalKey()),
              // Lay out at the destination width once. Animating the width
              // would rewrap the paragraph on every frame of a paste.
              padding: EdgeInsets.only(
                left: stacked ? 0 : leading,
                right: stacked ? 0 : trailing,
                bottom: (buttonWidth + _composerRowGap) * rowProgress,
              ),
              child: Transform.translate(
                offset: Offset(
                  stacked
                      ? (isExpanded ? leadingStep + buttonWidth + 2 : leading) *
                            (1 - rowProgress)
                      : 0,
                  0,
                ),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: buttonWidth),
                  child: Align(alignment: Alignment.centerLeft, child: child),
                ),
              ),
            );
            return Stack(
              key: const ValueKey('composer-controls'),
              children: [
                ClipRect(
                  child: OverflowBox(
                    fit: OverflowBoxFit.deferToChild,
                    alignment: Alignment.topLeft,
                    minWidth: fieldWidth,
                    maxWidth: fieldWidth,
                    child:
                        reducedMotion ||
                            MediaQuery.orientationOf(context) ==
                                Orientation.landscape ||
                            hasAttachments ||
                            (expansion > 0 && expansion < 1)
                        ? field
                        : AnimatedSize(
                            duration: const Duration(milliseconds: 240),
                            curve: Curves.easeOutCubic,
                            alignment: Alignment.topCenter,
                            child: field,
                          ),
                  ),
                ),
                Positioned(
                  left: 0,
                  bottom: 0,
                  child: Center(
                    child: _AttachmentTrigger(
                      turns: dictationTurns,
                      key: const ValueKey('composer-plus'),
                      size: buttonWidth,
                      enabled: enabled,
                      surface: attachmentSurface,
                      onTap: onAttachments,
                    ),
                  ),
                ),
                Positioned(
                  left: leadingStep,
                  bottom: 0,
                  child: SizedBox.square(
                    dimension: buttonWidth,
                    child: IconButton(
                      tooltip: 'Emoji',
                      style: _composerIconStyle,
                      icon: const Icon(BuzzIcons.smile, size: 24),
                      onPressed: enabled ? onEmoji : null,
                    ),
                  ),
                ),
                if (audienceSlot case final slot?)
                  Positioned(
                    left: audienceLeft,
                    bottom: 0,
                    width: slot.width,
                    child: Opacity(
                      opacity: !isExpanded || inlineWhileFocused
                          ? 1
                          : const Interval(0.65, 1).transform(expansion),
                      child: IgnorePointer(
                        ignoring:
                            isExpanded &&
                            !inlineWhileFocused &&
                            expansion < 0.95,
                        child: slot.stack,
                      ),
                    ),
                  ),
                if (showDictate)
                  AnimatedPositioned(
                    duration: transitionDuration,
                    curve: Curves.easeOutCubic,
                    right: showSend ? trailingStep : 0,
                    bottom: 0,
                    width: buttonWidth,
                    child: Center(
                      child: SizedBox.square(
                        dimension: buttonWidth,
                        child: IconButton(
                          tooltip: 'Dictate',
                          style: _composerIconStyle,
                          icon: const Icon(BuzzIcons.mic, size: 24),
                          onPressed: enabled ? onVoiceNote : null,
                        ),
                      ),
                    ),
                  ),
                Positioned(
                  right: 0,
                  bottom: 0,
                  child: IgnorePointer(
                    ignoring: !showSend,
                    child: AnimatedSwitcher(
                      duration: transitionDuration,
                      switchInCurve: Curves.easeOutCubic,
                      transitionBuilder: (child, animation) => FadeTransition(
                        opacity: animation,
                        child: ScaleTransition(scale: animation, child: child),
                      ),
                      child: !showSend
                          ? const SizedBox.shrink()
                          : defaultTargetPlatform == TargetPlatform.android
                          ? SizedBox.square(
                              // Keyed so the switcher animates it in and out
                              // rather than updating the empty box in place.
                              key: const ValueKey('composer-send'),
                              dimension: buttonWidth,
                              child: _SendButton(
                                isDisabled: onSend == null,
                                isSending: isSending,
                                onTap: onSend ?? () {},
                              ),
                            )
                          : IosGlassNavigationButton(
                              icon: IosGlassNavigationIcon.send,
                              semanticLabel: 'Send',
                              width: buttonWidth,
                              height: buttonWidth,
                              controlSize: buttonWidth,
                              iconSize: 24,
                              backgroundColor: onSend != null
                                  ? ChatColors.of(context).outgoing
                                  : context.colors.surfaceContainerHighest,
                              foregroundColor: onSend != null
                                  ? ChatColors.of(context).foreground
                                  : context.colors.onSurfaceVariant,
                              isBusy: isSending,
                              onPressed: onSend,
                            ),
                    ),
                  ),
                ),
              ],
            );
          },
        );
      },
    ),
  );
}

// Most long drafts already wrap in their first few words. Measure the rest
// only if the prefix fits, including for narrow glyphs and combining marks.
bool _draftWraps(
  String draft,
  double width,
  TextDirection direction,
  TextScaler scaler,
  TextStyle textStyle,
) {
  bool wraps(String text) {
    if (text.contains('\n')) return true;
    final painter = TextPainter(
      text: TextSpan(text: text, style: textStyle),
      textDirection: direction,
      textScaler: scaler,
      maxLines: 1,
    )..layout(maxWidth: width);
    final result = painter.didExceedMaxLines;
    painter.dispose();
    return result;
  }

  if (draft.length > 256 && wraps(draft.substring(0, 256))) return true;
  return wraps(draft);
}

const _composerIconStyle = ButtonStyle(
  padding: WidgetStatePropertyAll(EdgeInsets.zero),
  backgroundColor: WidgetStatePropertyAll(Colors.transparent),
  overlayColor: WidgetStatePropertyAll(Colors.transparent),
  shadowColor: WidgetStatePropertyAll(Colors.transparent),
  side: WidgetStatePropertyAll(BorderSide.none),
  splashFactory: NoSplash.splashFactory,
);
