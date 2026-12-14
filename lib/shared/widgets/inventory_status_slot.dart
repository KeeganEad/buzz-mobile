import 'package:flutter/material.dart';

import '../theme/theme.dart';

/// Aligns trailing status indicators on the inventory column.
class InventoryStatusSlot extends StatelessWidget {
  const InventoryStatusSlot({
    super.key,
    required this.child,
    this.trailingInset = 0,
  });
  final Widget child;
  final double trailingInset;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: BoxConstraints(
      // The existing status axis is one gutter, one half-step, and half
      // an inventory icon from the row edge.
      minWidth:
          2 * (Grid.gutter + Grid.half - trailingInset) +
          Grid.inventoryIconSize,
    ),
    child: Center(widthFactor: 1, child: child),
  );
}
