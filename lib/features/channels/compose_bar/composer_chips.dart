part of '../compose_bar.dart';

class _ComposerBuzzLinkChip extends StatelessWidget
    implements NativeTextChipSource {
  final IconData icon;
  final String label;
  final String semanticLabel;
  final TextStyle textStyle;

  const _ComposerBuzzLinkChip({
    required this.icon,
    required this.label,
    required this.semanticLabel,
    required this.textStyle,
  });

  @override
  NativeTextChip nativeChip(BuildContext context) => NativeTextChip(
    label: label,
    semanticsLabel: semanticLabel,
    ink: context.colors.primary,
    fill: context.colors.primary.withValues(alpha: 0.16),
    border: context.colors.primary.withValues(alpha: 0.12),
    cornerRadius: Radii.sm,
    fontWeight: 600,
    iconCodePoint: icon.codePoint,
    iconFontFamily: icon.fontFamily,
  );

  @override
  Widget build(BuildContext context) {
    final style = textStyle.copyWith(
      color: context.colors.primary,
      fontWeight: FontWeight.w600,
      height: 1,
    );
    final fontSize = style.fontSize ?? 16;
    return Semantics(
      label: semanticLabel,
      excludeSemantics: true,
      child: Container(
        key: ValueKey('composer-buzz-link-chip:$label'),
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
        decoration: BoxDecoration(
          color: context.colors.primary.withValues(alpha: 0.16),
          borderRadius: BorderRadius.circular(Radii.sm),
          border: Border.all(
            color: context.colors.primary.withValues(alpha: 0.12),
          ),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(icon, size: fontSize * 0.95, color: context.colors.primary),
            const SizedBox(width: Grid.quarter + 1),
            Text(label, style: style),
          ],
        ),
      ),
    );
  }
}

/// One selected mention: a person (`@` prefix) or an agent (bot icon).
/// Semantics name the chip once, so a screen reader has one stop per
/// mention rather than its hidden source characters.
class _ComposerMentionChip extends StatelessWidget
    implements NativeTextChipSource {
  final String pubkey;
  final String? avatar;
  final String label;
  final bool isAgent;
  final TextStyle textStyle;

  const _ComposerMentionChip({
    required this.pubkey,
    required this.avatar,
    required this.label,
    required this.isAgent,
    required this.textStyle,
  });

  String get _semanticLabel =>
      isAgent ? 'Agent mention: $label' : 'Mention: $label';

  /// The native field draws the pill without a portrait: a person's name
  /// after `@`, an agent's after the bot icon.
  @override
  NativeTextChip nativeChip(BuildContext context) => NativeTextChip(
    label: isAgent ? label : '@$label',
    semanticsLabel: _semanticLabel,
    ink: context.colors.primary,
    fill: context.colors.primary.withValues(alpha: 0.16),
    cornerRadius: isAgent ? Radii.sm : Radii.full,
    iconCodePoint: isAgent ? BuzzIcons.bot.codePoint : null,
    iconFontFamily: isAgent ? BuzzIcons.bot.fontFamily : null,
  );

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: _semanticLabel,
      excludeSemantics: true,
      child: MessageMentionPill(
        key: ValueKey(
          isAgent
              ? 'composer-agent-mention-chip'
              : 'composer-person-mention-chip',
        ),
        pubkey: pubkey,
        candidateAvatar: avatar,
        composer: true,
        label: label,
        isAgent: isAgent,
        textStyle: textStyle,
      ),
    );
  }
}

/// Routes user edits through [_MarkdownEditingController.formatUserEdit] so
/// composer chips follow their editing rules.
class _ComposerChipEditingFormatter extends TextInputFormatter {
  final _MarkdownEditingController controller;

  _ComposerChipEditingFormatter(this.controller);

  @override
  TextEditingValue formatEditUpdate(
    TextEditingValue oldValue,
    TextEditingValue newValue,
  ) => controller.formatUserEdit(oldValue, newValue);
}

/// Marks Undo and Redo for [_MarkdownEditingController].
/// `UndoHistory` lets an ancestor override its undo and redo actions; this
/// one tells the controller which way the history is moving while the
/// default action restores the value. The formatter can then tell a
/// restored value from a key press that happens to land on earlier text,
/// and the controller restores the bindings it held with that text, so the
/// first of two namesake chips comes back with its own recipient.
class _ComposerHistoryAction<T extends Intent> extends Action<T> {
  final _MarkdownEditingController controller;

  _ComposerHistoryAction(this.controller);

  @override
  bool isEnabled(T intent, [BuildContext? context]) =>
      callingAction?.isEnabled(intent) ?? false;

  @override
  Object? invoke(T intent, [BuildContext? context]) {
    final history = callingAction;
    if (history == null) return null;
    controller._historyDirection = intent is RedoTextIntent ? 1 : -1;
    try {
      return history.invoke(intent);
    } finally {
      controller._historyDirection = 0;
    }
  }
}
