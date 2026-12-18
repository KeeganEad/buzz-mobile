part of '../adaptive_conversation_pane.dart';

const _conversationPrompt = 'Select a conversation';

class _DuoConversationPrompt extends StatelessWidget {
  const _DuoConversationPrompt();

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      primary: false,
      padding: const EdgeInsets.all(Grid.gutter),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          CircleAvatar(
            radius: Grid.md,
            backgroundColor: context.controlSurface,
            foregroundColor: context.colors.onSurface,
            child: const Icon(BuzzIcons.messageCircle, size: Grid.md),
          ),
          const SizedBox(height: Grid.xs),
          Text(
            _conversationPrompt,
            textAlign: TextAlign.center,
            style: context.textTheme.titleMedium,
          ),
          const SizedBox(height: Grid.half),
          Text(
            'Read and reply to messages here.',
            textAlign: TextAlign.center,
            style: context.textTheme.bodyMedium?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
        ],
      ),
    );
  }
}
