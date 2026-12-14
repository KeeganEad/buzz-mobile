part of '../settings_page.dart';

/// Whether this build has extension destinations to list.
bool _extensionsVisible(WidgetRef ref) =>
    ref.watch(extensionDestinationsProvider).isNotEmpty;

/// A switch per compiled-in extension destination, to show or hide its
/// navigation entry on this device.
class _ExtensionsSection extends ConsumerWidget {
  const _ExtensionsSection({this.label});

  /// Shown above the card where no page title names the section.
  final String? label;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final destinations = ref.watch(extensionDestinationsProvider);
    final shown = ref.watch(extensionDestinationShownProvider);
    final visibility = ref.read(extensionDestinationShownProvider.notifier);
    return AppListCard(
      label: label,
      verticalPadding: Grid.twelve,
      children: [
        for (final hosted in destinations)
          Builder(
            builder: (context) {
              final value = shown[hosted.semanticsIdentifier] ?? true;
              void setShown(bool shown) =>
                  unawaited(visibility.setShown(hosted, shown));
              return MergeSemantics(
                // The merged switch carries the identifier, for UI automation.
                child: Semantics(
                  identifier: hosted.visibilitySemanticsIdentifier,
                  child: Stack(
                    alignment: Alignment.centerRight,
                    children: [
                      AppListRow(
                        icon: hosted.destination.icon,
                        title: hosted.destination.label,
                        // Reserve horizontal room without letting the switch's
                        // 48dp layout height expand the row.
                        trailing: const SizedBox(width: 60),
                        onTap: () => setShown(!value),
                      ),
                      Positioned.fill(
                        right: Grid.xs,
                        child: Align(
                          alignment: Alignment.centerRight,
                          child: Switch.adaptive(
                            value: value,
                            onChanged: setShown,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              );
            },
          ),
      ],
    );
  }
}
