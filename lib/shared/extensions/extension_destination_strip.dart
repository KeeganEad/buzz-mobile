import 'package:flutter/material.dart';

import '../theme/theme.dart';
import 'extension_destination_button.dart';
import 'extension_registry.dart';

/// Navigation buttons for compiled-in extension destinations, each after a
/// gap so they follow the control before them, across a bar or down a rail.
/// The caller passes only the destinations there is room for. With none, it
/// takes no space.
class ExtensionDestinationStrip extends StatelessWidget {
  const ExtensionDestinationStrip({
    required this.destinations,
    required this.size,
    this.axis = Axis.horizontal,
    this.floating = false,
    this.canOpen,
    super.key,
  });

  final List<HostedExtensionDestination> destinations;

  /// Each button's diameter, matching the controls beside it.
  final double size;

  final Axis axis;

  /// Lifts each button off the content under it, as a bottom bar does.
  final bool floating;

  /// Checked on each tap, as [ExtensionDestinationButton.canOpen] is.
  final bool Function()? canOpen;

  @override
  Widget build(BuildContext context) {
    if (destinations.isEmpty) return const SizedBox.shrink();
    final gap = axis == Axis.vertical
        ? const SizedBox(height: Grid.xs)
        : const SizedBox(width: Grid.xs);
    final buttons = [
      for (final destination in destinations) ...[
        gap,
        ExtensionDestinationButton(
          destination: destination,
          size: size,
          floating: floating,
          canOpen: canOpen,
        ),
      ],
    ];
    return Flex(
      direction: axis,
      mainAxisSize: MainAxisSize.min,
      children: buttons,
    );
  }
}
