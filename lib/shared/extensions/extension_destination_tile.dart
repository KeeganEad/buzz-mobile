import 'dart:async';

import 'package:flutter/material.dart';

import 'extension_destination_button.dart';
import 'extension_registry.dart';

/// A list row for one extension destination, for layouts without a tab bar.
class ExtensionDestinationTile extends StatelessWidget {
  const ExtensionDestinationTile({
    required this.destination,
    this.canOpen,
    super.key,
  });

  final HostedExtensionDestination destination;

  /// Checked on each tap, as [ExtensionDestinationButton.canOpen] is.
  final bool Function()? canOpen;

  @override
  Widget build(BuildContext context) => Semantics(
    identifier: destination.semanticsIdentifier,
    child: ListTile(
      leading: Icon(destination.destination.icon),
      title: Text(destination.destination.label),
      onTap: () {
        if (!(canOpen?.call() ?? true)) return;
        unawaited(openExtensionDestination(context, destination));
      },
    ),
  );
}
