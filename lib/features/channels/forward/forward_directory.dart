import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/identity_names/identity_names_provider.dart';
import '../../../shared/me/default_agent.dart';
import '../../../shared/me/me_assistants.dart';
import '../../../shared/profile/user_cache_provider.dart';
import '../../../shared/relay/relay.dart';
import '../channel.dart';
import '../channel_management_provider.dart';
import '../channels_provider.dart';
import '../dm_channel_labels.dart';
import '../mentions/mention_candidates.dart';
import '../mentions/mention_candidates_provider.dart';
import 'forward_models.dart';

/// [mentionHistoryProvider] key for people picked in the Forward sheet.
const forwardMentionHistoryKey = 'forward';

/// Most people a forward can go to at once, as a DM holds.
const forwardMaxPeople = 8;

/// Whether a forward can be sent to [channel] from this phone.
///
/// A conversation is a destination when the viewer is in it and it takes new
/// messages. Forums are left out: a forum post is not a chat message.
bool isForwardDestination(Channel channel) =>
    channel.isMember && !channel.isArchived && !channel.isForum;

ForwardConversationKind _kindOf(Channel channel) => channel.isDm
    ? ForwardConversationKind.dm
    : channel.isSolo
    ? ForwardConversationKind.solo
    : ForwardConversationKind.channel;

/// What the Forward picker lists for [query]: the pinned New Solo chat and
/// Bestie rows, then the viewer's writable conversations newest first, and,
/// once a name is typed, matching people. Typing narrows by name.
final forwardPickerDataProvider = Provider.autoDispose
    .family<ForwardPickerData, String>((ref, rawQuery) {
      final query = rawQuery.trim();
      final needle = query.toLowerCase();
      final viewer = ref.watch(myPubkeyProvider);
      final sources = ref.watch(identityNameSourcesProvider);
      final channelsAsync = ref.watch(channelsProvider);
      final channels = channelsAsync.isLoading || channelsAsync.hasError
          ? const <Channel>[]
          : channelsAsync.value ?? const <Channel>[];
      final notifier = ref.read(channelsProvider.notifier);

      final bestie = ref.watch(defaultAgentProvider).value;
      final assistants = ref.watch(meAssistantsProvider).value ?? const [];
      final agent = assistants.where((a) => a.pubkey == bestie).firstOrNull;
      final agentName = agent == null
          ? null
          : sources
                .scope(
                  [agent.pubkey],
                  agentPubkeys: {agent.pubkey},
                  fallbackNames: {agent.pubkey: ?agent.displayName},
                )
                .labelFor(agent.pubkey);
      final bestiePerson = bestie == null
          ? null
          : ForwardPerson(
              pubkey: bestie,
              label: agentName ?? 'Bestie',
              avatarUrl: agent?.avatarUrl,
              isAgent: true,
            );

      Channel? bestieDm;
      if (bestie != null) {
        bestieDm = channels
            .where(
              (c) => isActiveDirectConversation(
                c,
                notifier.cachedMembersForChannel(c.id),
                viewer,
                bestie,
              ),
            )
            .firstOrNull;
      }

      ForwardConversation conversation(Channel channel) => ForwardConversation(
        id: channel.id,
        label: resolveDmChannelDisplayLabel(
          channel,
          names: sources,
          currentPubkey: viewer,
        ),
        kind: _kindOf(channel),
        isPrivate: channel.isPrivate || channel.isDm || channel.isSolo,
        lastActivity: channel.lastMessageAt ?? channel.createdAt,
      );

      final all =
          [
            for (final channel in channels)
              if (isForwardDestination(channel) && channel.id != bestieDm?.id)
                conversation(channel),
          ]..sort(
            (a, b) => (b.lastActivity ?? DateTime(0)).compareTo(
              a.lastActivity ?? DateTime(0),
            ),
          );
      final conversations = [
        for (final c in all)
          if (needle.isEmpty || c.label.toLowerCase().contains(needle)) c,
      ];

      final ForwardTarget? bestieTarget = bestieDm != null
          ? ForwardConversationTarget(conversation(bestieDm))
          : bestiePerson == null
          ? null
          : ForwardPeopleTarget([bestiePerson]);
      bool matches(String label) =>
          needle.isEmpty || label.toLowerCase().contains(needle);

      var people = const <ForwardPerson>[];
      var searching = false;
      var searchFailed = false;
      if (query.isNotEmpty) {
        final ranked = ref.watch(
          recipientCandidatesProvider((
            query: query,
            historyKey: forwardMentionHistoryKey,
            unsharedAgents: false,
            channelId: null,
          )),
        );
        searching = ref.watch(recipientSearchPendingProvider(query));
        searchFailed = ref.watch(recipientSearchFailedProvider(query));
        final cache = ref.watch(userCacheProvider);
        final names = sources.scope(
          [for (final c in ranked) c.pubkey],
          agentPubkeys: {
            for (final c in ranked)
              if (c.isAgent) c.pubkey,
          },
          fallbackNames: {for (final c in ranked) c.pubkey: c.pickerLabel},
        );
        people = [
          for (final c in ranked)
            if (c.pubkey != viewer?.toLowerCase())
              ForwardPerson(
                pubkey: c.pubkey,
                label: names.labelFor(c.pubkey),
                detail: recipientRowDetail(c, viewer, cache),
                avatarUrl: c.avatarUrl ?? cache[c.pubkey]?.avatarUrl,
                isAgent: c.isAgent,
              ),
        ];
      }

      return ForwardPickerData(
        newSolo: agent != null && bestiePerson != null
            ? (matches('New Solo chat') || matches(bestiePerson.label)
                  ? ForwardNewSoloTarget(bestiePerson)
                  : null)
            : null,
        bestie: bestieTarget != null && matches(bestieTarget.label)
            ? bestieTarget
            : null,
        conversations: conversations,
        people: people,
        searching: searching,
        searchFailed: searchFailed,
      );
    });
