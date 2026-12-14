import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../theme/theme_provider.dart';
import 'extension_registry.dart';

/// Whether each compiled-in destination is shown on this device, keyed by
/// [HostedExtensionDestination.semanticsIdentifier]: the user's choice from
/// Settings, else the destination's `visibleByDefault`.
final extensionDestinationShownProvider =
    NotifierProvider<ExtensionDestinationShown, Map<String, bool>>(
      ExtensionDestinationShown.new,
    );

class ExtensionDestinationShown extends Notifier<Map<String, bool>> {
  @override
  Map<String, bool> build() {
    final prefs = ref.watch(savedPrefsProvider);
    return {
      for (final hosted in ref.watch(extensionDestinationsProvider))
        hosted.semanticsIdentifier:
            prefs.getBool(_key(hosted)) ?? hosted.destination.visibleByDefault,
    };
  }

  /// Shows or hides [hosted]'s navigation entry and saves the choice.
  Future<void> setShown(HostedExtensionDestination hosted, bool shown) async {
    if (state[hosted.semanticsIdentifier] == shown) return;
    state = {...state, hosted.semanticsIdentifier: shown};
    await ref.read(savedPrefsProvider).setBool(_key(hosted), shown);
  }
}

/// Keyed by extension and destination id, so the choice survives a
/// destination moving within its extension's list.
String _key(HostedExtensionDestination hosted) =>
    '${hosted.semanticsIdentifier}-shown';

/// The destinations navigation shows, in registry order.
final shownExtensionDestinationsProvider =
    Provider<List<HostedExtensionDestination>>((ref) {
      final destinations = ref.watch(extensionDestinationsProvider);
      // No extensions, no host and no saved choices to read.
      if (destinations.isEmpty) return const [];
      final shown = ref.watch(extensionDestinationShownProvider);
      final visible = [
        for (final hosted in destinations)
          if (shown[hosted.semanticsIdentifier] ?? true) hosted,
      ];
      return visible.length == destinations.length
          ? destinations
          : List.unmodifiable(visible);
    });
