part of '../compose_bar.dart';

/// Wraps the selection in Markdown, for the Format menu and keyboard.
void Function(String prefix, [String? suffix]) _composerFormatter(
  _MarkdownEditingController controller,
  FocusNode focusNode,
  ObjectRef<bool> isModifyingText,
) =>
    (prefix, [suffix]) => _applyComposerFormat(
      controller,
      focusNode,
      isModifyingText,
      prefix,
      suffix,
    );

void _applyComposerFormat(
  _MarkdownEditingController controller,
  FocusNode focusNode,
  ObjectRef<bool> isModifyingText,
  String prefix, [
  String? suffix,
]) {
  suffix ??= prefix;
  final text = controller.text;
  final sel = controller.selection;
  if (!sel.isValid) return;

  isModifyingText.value = true;
  try {
    // The selected text is kept between the delimiters, so a chip in it
    // keeps its recipient; an empty selection gets the caret between them.
    final selected = text.substring(sel.start, sel.end);
    _replaceComposerRange(
      controller,
      start: sel.start,
      end: sel.end,
      replacement: '$prefix$selected$suffix',
      caret: sel.isCollapsed
          ? sel.start + prefix.length
          : sel.start + prefix.length + selected.length + suffix.length,
      keptShift: prefix.length,
    );
  } finally {
    isModifyingText.value = false;
  }
  focusNode.requestFocus();
}
