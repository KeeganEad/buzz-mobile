import 'package:clock/clock.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/agents/is_quiet_agent_message.dart';
import '../../shared/mentions/mention_tags.dart';
import '../../shared/relay/relay.dart';

const _messageLimit = 500;

typedef NetworkBrief = ({
  DateTime date,
  int messages,
  int authors,
  int mentions,
  Map<String, int> channels,
  bool capped,
});

/// One bounded read across the active relay, under the viewer's own access.
final networkBriefProvider = FutureProvider.autoDispose<NetworkBrief?>((
  ref,
) async {
  final config = ref.watch(relayConfigProvider);
  final viewer = ref.watch(myPubkeyProvider);
  if (config.nsec == null || viewer == null) return null;
  ref.listen(
    relaySessionProvider.select(
      (session) => session.status == SessionStatus.connected,
    ),
    (_, connected) {
      if (connected) ref.invalidateSelf();
    },
  );

  final now = clock.now().toLocal();
  final midnight = DateTime(now.year, now.month, now.day);
  final sample = await readNetworkMessages(
    ref.read(relaySessionProvider.notifier),
    from: midnight,
    until: now,
  );
  final authors = <String>{};
  final channels = <String, int>{};
  var mentions = 0;
  for (final event in sample.events) {
    final channel = event.channelId!;
    authors.add(event.pubkey);
    channels.update(channel, (count) => count + 1, ifAbsent: () => 1);
    if (event.pubkey != viewer && tagsAddress(event.tags, viewer)) {
      mentions++;
    }
  }
  return (
    date: now,
    messages: sample.events.length,
    authors: authors.length,
    mentions: mentions,
    channels: Map<String, int>.unmodifiable(channels),
    capped: sample.capped,
  );
}, retry: (_, _) => null);

/// The briefing and detail view use the same bounded reads and event rules.
Future<({List<NostrEvent> events, bool capped})> readNetworkMessages(
  RelaySessionNotifier relay, {
  required DateTime from,
  required DateTime until,
  Set<String>? channels,
}) async {
  if (channels?.isEmpty == true) {
    return (events: const <NostrEvent>[], capped: false);
  }
  final since = from.millisecondsSinceEpoch ~/ 1000;
  final end = until.millisecondsSinceEpoch ~/ 1000;
  final events = await relay.queryRelay([
    NostrFilter(
      kinds: EventKind.channelMessageEventKinds,
      since: since,
      until: end,
      limit: _messageLimit,
      tags: {if (channels != null) '#h': channels.toList()},
    ),
  ]);
  final seen = <String>{};
  return (
    events: [
      for (final event in events)
        if (event.channelId case final channel?
            when channel.isNotEmpty &&
                (channels?.contains(channel) ?? true) &&
                event.createdAt >= since &&
                event.createdAt <= end &&
                EventKind.channelMessageEventKinds.contains(event.kind) &&
                !isQuietAgentMessage(event.tags) &&
                seen.add(event.id))
          event,
    ],
    capped: events.length >= _messageLimit,
  );
}
