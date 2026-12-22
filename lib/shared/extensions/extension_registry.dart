import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../extensions.dart';
import 'app_extension_host.dart';

/// The extensions compiled into this build. Tests override it.
final buzzExtensionsProvider = Provider<List<BuzzExtension>>(
  (ref) => buzzExtensions(),
);

/// One extension destination, with the extension that contributed it.
@immutable
class HostedExtensionDestination {
  const HostedExtensionDestination({
    required this.extensionId,
    required this.destination,
  });

  final String extensionId;
  final ExtensionDestination destination;

  /// Stable accessibility identifier for the destination's navigation entry,
  /// so UI automation can find it across releases and locales.
  String get semanticsIdentifier =>
      'extension-destination-$extensionId-${destination.id}';

  /// Stable accessibility identifier for the destination's switch in
  /// Settings, matching [semanticsIdentifier].
  String get visibilitySemanticsIdentifier =>
      'extension-visibility-$extensionId-${destination.id}';
}

/// Every compiled-in extension's top-level destinations, in registry order.
///
/// An extension that throws while listing its destinations is reported and
/// left out, so one faulty extension can't take down the app's navigation. A
/// destination whose identifier repeats an earlier one is reported and left
/// out too, so UI automation can tell every entry apart.
final extensionDestinationsProvider =
    Provider<List<HostedExtensionDestination>>((ref) {
      final extensions = ref.watch(buzzExtensionsProvider);
      if (extensions.isEmpty) return const [];
      final host = ref.watch(extensionHostProvider);
      final destinations = <HostedExtensionDestination>[];
      final identifiers = <String>{};
      for (final extension in extensions) {
        final List<ExtensionDestination> contributed;
        try {
          contributed = extension.destinations(host);
        } catch (error, stackTrace) {
          FlutterError.reportError(
            FlutterErrorDetails(
              exception: error,
              stack: stackTrace,
              library: 'buzz extensions',
              context: ErrorDescription(
                'while listing destinations of extension ${extension.id}',
              ),
            ),
          );
          continue;
        }
        for (final destination in contributed) {
          final hosted = HostedExtensionDestination(
            extensionId: extension.id,
            destination: destination,
          );
          if (!identifiers.add(hosted.semanticsIdentifier)) {
            FlutterError.reportError(
              FlutterErrorDetails(
                exception: StateError(
                  'Duplicate extension destination '
                  '${hosted.semanticsIdentifier}',
                ),
                library: 'buzz extensions',
                context: ErrorDescription(
                  'while listing destinations of extension ${extension.id}',
                ),
              ),
            );
            continue;
          }
          destinations.add(hosted);
        }
      }
      return List.unmodifiable(destinations);
    });
