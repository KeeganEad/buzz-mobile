part of '../compose_bar.dart';

/// The Format menu's choices: title, then the delimiters wrapped around the
/// selection.
const _composerFormatChoices = [
  ('Bold', '**', '**'),
  ('Italic', '_', '_'),
  ('Strikethrough', '~~', '~~'),
  ('Code', '`', '`'),
  ('Code block', '```\n', '\n```'),
];

/// The iOS native field's edit menu additions, the same actions as
/// [_ComposerSelectionMenu]: a Format submenu over a selection, and Paste
/// Image beside the system's Paste when the pasteboard also holds text.
List<NativeTextMenuItem> _composerNativeMenuItems({
  required bool canFormat,
  required bool clipboardHasImage,
}) => [
  if (canFormat)
    NativeTextMenuItem(
      id: 'format',
      title: 'Format',
      requiresSelection: true,
      children: [
        for (var i = 0; i < _composerFormatChoices.length; i++)
          NativeTextMenuItem(
            id: 'format:$i',
            title: _composerFormatChoices[i].$1,
          ),
      ],
    ),
  if (clipboardHasImage)
    const NativeTextMenuItem(
      id: 'pasteImage',
      title: 'Paste Image',
      requiresText: true,
    ),
];

void _runComposerNativeMenuAction(
  String id, {
  required void Function(String prefix, [String? suffix]) format,
  required VoidCallback pasteImage,
}) {
  if (id == 'pasteImage') return pasteImage();
  final choice = _composerFormatChoices[int.parse(id.split(':').last)];
  format(choice.$2, choice.$3);
}

/// Formatting belongs to the selected text, alongside the platform edit actions.
class _ComposerSelectionMenu extends HookWidget {
  const _ComposerSelectionMenu({
    required this.editable,
    required this.onFormat,
    required this.clipboardHasImage,
    required this.onPasteImage,
  });
  final EditableTextState editable;
  final void Function(String, [String?]) onFormat;
  final bool clipboardHasImage;
  final VoidCallback onPasteImage;

  @override
  Widget build(BuildContext context) {
    final formatting = useState(false);
    final pendingFormat = useRef(false);
    final nativeController = useMemoized(
      () => SystemContextMenuController(
        onSystemHide: () {
          if (!context.mounted) return;
          if (pendingFormat.value) {
            pendingFormat.value = false;
            formatting.value = true;
          } else {
            editable.hideToolbar(false);
          }
        },
      ),
    );
    useEffect(() => nativeController.dispose, [nativeController]);
    final value = editable.textEditingValue;
    final canFormat =
        !editable.widget.readOnly &&
        value.selection.isValid &&
        !value.selection.isCollapsed;
    const formats = _composerFormatChoices;
    void apply(String prefix, String suffix) {
      editable.hideToolbar(false);
      if (!editable.mounted || editable.textEditingValue != value) return;
      onFormat(prefix, suffix);
    }

    final native =
        defaultTargetPlatform == TargetPlatform.iOS &&
        SystemContextMenu.isSupportedByField(editable);
    if (native) {
      final menu = SystemContextMenu.editableText(
        editableTextState: editable,
        items: formatting.value && canFormat
            ? [
                for (final style in formats)
                  IOSSystemContextMenuItemCustom(
                    title: style.$1,
                    onPressed: () => apply(style.$2, style.$3),
                  ),
              ]
            : [
                if (canFormat)
                  IOSSystemContextMenuItemCustom(
                    title: 'Format',
                    onPressed: () => pendingFormat.value = true,
                  ),
                if (clipboardHasImage)
                  IOSSystemContextMenuItemCustom(
                    title: 'Paste Image',
                    onPressed: onPasteImage,
                  ),
                ...SystemContextMenu.getDefaultItems(editable),
              ],
      );
      if (menu.items.isEmpty) return const SizedBox.shrink();
      nativeController.showWithItems(
        menu.anchor,
        menu.items
            .map((item) => item.getData(WidgetsLocalizations.of(context)))
            .toList(),
      );
      return const SizedBox.shrink();
    }
    final items = formatting.value && canFormat
        ? [
            for (final style in formats)
              ContextMenuButtonItem(
                label: style.$1,
                onPressed: () => apply(style.$2, style.$3),
              ),
          ]
        : [
            if (_usesMobileComposer && canFormat)
              ContextMenuButtonItem(
                label: 'Format',
                onPressed: () => formatting.value = true,
              ),
            if (defaultTargetPlatform == TargetPlatform.iOS &&
                clipboardHasImage)
              ContextMenuButtonItem(
                label: 'Paste Image',
                onPressed: onPasteImage,
              ),
            ...editable.contextMenuButtonItems,
          ];
    return AdaptiveTextSelectionToolbar.buttonItems(
      anchors: editable.contextMenuAnchors,
      buttonItems: items,
    );
  }
}
