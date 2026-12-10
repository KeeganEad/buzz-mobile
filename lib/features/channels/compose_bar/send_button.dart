part of '../compose_bar.dart';

class _SendButton extends StatelessWidget {
  final bool isSending;
  final bool isDisabled;
  final VoidCallback onTap;

  const _SendButton({
    required this.isSending,
    required this.onTap,
    this.isDisabled = false,
  });

  @override
  Widget build(BuildContext context) {
    // Sized by the composer controls.
    return IconButton(
      tooltip: 'Send',
      onPressed: (isSending || isDisabled)
          ? null
          : () => _runComposerAction(onTap),
      style: IconButton.styleFrom(
        backgroundColor: ChatColors.of(context).outgoing,
        disabledBackgroundColor: context.colors.surfaceContainerHighest,
        shape: const CircleBorder(),
      ),
      padding: EdgeInsets.zero,
      icon: isSending
          ? BuzzLoadingIndicator(
              size: 18,
              // Sending disables the button, so match the disabled fill.
              color: context.colors.onSurfaceVariant,
              semanticLabel: 'Sending message',
            )
          : Icon(
              BuzzIcons.arrowUp,
              size: defaultTargetPlatform == TargetPlatform.android ? 24 : 18,
              color: isDisabled
                  ? context.colors.onSurfaceVariant
                  : ChatColors.of(context).foreground,
            ),
    );
  }
}

String _formatUploadError(Object error) => relayErrorText(error);
