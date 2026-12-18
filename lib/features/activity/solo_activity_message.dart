import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/agents/quiet_agent_messages.dart';
import '../../shared/relay/relay.dart';
import '../channels/me/me_messages_provider.dart';

/// A channel flag has no sender. Use the most recent visible incoming Solo
/// message, or only the requested message for a message-specific flag.
final soloActivityMessageProvider = Provider.autoDispose
    .family<NostrEvent?, ({String channel, String? target, String? viewer})>((
      ref,
      key,
    ) {
      final quiet = ref.watch(quietAgentMessagesProvider);
      return ref.watch(
        meMessagesProvider(key.channel).select((state) {
          NostrEvent? latest;
          for (final e in state.asData?.value ?? const <NostrEvent>[]) {
            if (key.target != null && e.id != key.target) continue;
            if (e.pubkey == key.viewer ||
                !EventKind.channelMessageEventKinds.contains(e.kind) ||
                e.content.trim().isEmpty ||
                quiet.isQuiet(
                  e,
                  channelType: 'stream',
                  channelId: key.channel,
                )) {
              continue;
            }
            if (latest == null || e.createdAt > latest.createdAt) latest = e;
          }
          return latest;
        }),
      );
    });
