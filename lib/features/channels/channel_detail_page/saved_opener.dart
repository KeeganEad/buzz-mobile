part of '../channel_detail_page.dart';

/// The thread opener a Messages row landed on, as this device saved it with
/// its thread, while the opener is missing from [events] and its read by ID
/// hasn't come back empty. This keeps an opener that is out of the loaded
/// conversation reachable offline, as opening the saved thread did. It is
/// shown only: nothing holds it, so the relay's copy replaces it, and a read
/// that finds nothing drops it.
NostrEvent? _savedThreadOpener(
  WidgetRef ref, {
  required String channelId,
  required String? openerId,
  required List<NostrEvent> events,
  required bool readFoundNothing,
}) {
  final wanted =
      openerId != null &&
      !readFoundNothing &&
      !events.any((event) => event.id == openerId);
  final saved = wanted
      ? ref
            .watch(
              savedThreadPreviewProvider((
                channelId: channelId,
                rootId: openerId,
              )),
            )
            .value
      : null;
  return saved?.where((event) => event.id == openerId).firstOrNull;
}

/// [events] with [savedOpener] in its place, when there is one.
List<NostrEvent> _withSavedOpener(
  List<NostrEvent> events,
  NostrEvent? savedOpener,
) => savedOpener == null
    ? events
    : ([...events, savedOpener]
        ..sort(compareChannelTimelineEventsChronologically));
