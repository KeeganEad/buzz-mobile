import 'package:flutter/material.dart';

import 'anchored_popover_menu.dart';

/// Header menus animate as one surface, including their checked items.
class HeaderMenuButton<T> extends StatelessWidget {
  const HeaderMenuButton({
    super.key,
    required this.tooltip,
    required this.itemBuilder,
    required this.onSelected,
    required this.child,
    this.enabled = true,
    this.width = 248,
    this.color,
  });
  final String tooltip;
  final PopupMenuItemBuilder<T> itemBuilder;
  final ValueChanged<T> onSelected;
  final Widget child;
  final bool enabled;
  final double width;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    Future<void> open() async {
      final items = itemBuilder(context);
      if (items.isEmpty) return;
      final value = await showAnchoredPopoverContent<T>(
        startScale: .8,
        context: context,
        items: items,
        width: width,
        color: color,
        menuPadding: const EdgeInsets.all(6),
        alignment: AnchoredPopoverAlignment.end,
        surfaceKey: const ValueKey('header-menu-surface'),
      );
      if (context.mounted && value != null) onSelected(value);
    }

    return IconButton(
      tooltip: tooltip,
      onPressed: enabled ? open : null,
      padding: EdgeInsets.zero,
      icon: child,
    );
  }
}
