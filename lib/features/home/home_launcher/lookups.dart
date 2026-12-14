part of '../home_launcher.dart';

Future<String?> _phoneRead(
  WidgetRef ref,
  String subject,
  bool Function() current,
  bool shareRelayContext,
) async {
  switch (subject) {
    case 'top_today':
    case 'top_week':
      final range = subject == 'top_week'
          ? HomeActivityRange.thisWeek
          : HomeActivityRange.today;
      final provider = homeActivityProvider(range);
      final subscription = ref.listenManual(provider, (_, _) {});
      final HomeActivity activity;
      try {
        activity = await ref.read(provider.future);
      } finally {
        subscription.close();
      }
      if (!current()) return null;
      return jsonEncode({
        'period': range.label,
        'capped': activity.capped,
        'scope': 'joined team channels, excluding direct and solo chats',
        'rows': [
          for (final row in activity.channels)
            if (!row.channel.isPrivate && !row.channel.isUnlisted)
              {
                'channel': row.channel.id,
                'text': row.channel.name.characters.take(120).toString(),
                'value': row.messages.length,
              }
            else
              {'text': 'Restricted channel', 'value': row.messages.length},
        ],
      });

    case 'profile':
      final profile = await ref.read(profileProvider.future);
      if (!current() || profile?.pubkey != ref.read(myPubkeyProvider)) {
        return null;
      }
      return profile?.displayName;
    case 'unread_activity':
    case 'recent_activity':
      await ref.read(activityProvider.future);
      if (!current()) return null;
      final brief = ref.read(
        subject == 'recent_activity'
            ? homeRecentActivityProvider
            : homeInboxBriefProvider,
      );
      return (shareRelayContext ? brief.display : brief.spoken).characters
          .take(600)
          .toString();
    default:
      return null;
  }
}

Future<String?> _recentChannel(WidgetRef ref, bool Function() active) async {
  final relay = ref.read(relaySessionProvider.notifier);
  final solo =
      ref.read(meGroupsProvider).asData?.value.channels ?? const <String>[];
  final now = clock.now().toLocal();
  final inventory = await ref.read(channelsProvider.future);
  if (!active()) return null;
  final result = await readNetworkMessages(
    relay,
    from: now.subtract(const Duration(hours: 1)),
    until: now,
    channels: homeTeamChannelIds(inventory, solo),
  );
  return latestConversationChannel(result.events);
}

Future<
  ({
    String answer,
    String? summaryForConversation,
    HomeLookup? lookup,
    List<String> excerpts,
  })?
>
_localLookup({
  required WidgetRef ref,
  required HomeConversationReply reply,
  required bool Function() active,
  required ValueNotifier<String?> progress,
  required ValueNotifier<String?> note,
  required String text,
  required bool shareRelayContext,
  required Map<String, String> names,
  required ValueChanged<HomeCommand> open,
}) async {
  final lower = text.toLowerCase();
  final String answer;
  String? summaryForConversation;
  HomeLookup? lookup;
  var excerpts = const <String>[];
  switch (reply.action) {
    case HomeConversationAction.recentActivity:
    case HomeConversationAction.inboxBrief:
    case HomeConversationAction.messages:
    case HomeConversationAction.activity:
      // Opening these views requires an explicit local navigation
      // request. A model can otherwise confuse a question with a tab.
      progress.value = 'Checking Activity…';
      try {
        await ref.read(activityProvider.future);
        if (!active()) return null;
        final inbox = ref.read(
          reply.action == HomeConversationAction.recentActivity
              ? homeRecentActivityProvider
              : homeInboxBriefProvider,
        );
        lookup = (
          action: reply.action == HomeConversationAction.recentActivity
              ? HomeConversationAction.recentActivity
              : HomeConversationAction.inboxBrief,
          query: null,
        );
        answer = inbox.display;
        summaryForConversation = inbox.spoken;
        excerpts = inbox.excerpts;
      } catch (_) {
        if (active()) note.value = 'I couldn’t load your Activity.';
        return null;
      }
    case HomeConversationAction.briefing:
      progress.value = 'Checking the network…';
      final snapshot = ref.read(networkBriefProvider);
      final cached = snapshot.asData?.value;
      final now = clock.now().toLocal();
      final forceRefresh = const {
        'refresh',
        'refresh the briefing',
      }.contains(text.toLowerCase());
      try {
        final result =
            !forceRefresh &&
                cached != null &&
                DateUtils.isSameDay(now, cached.date) &&
                !now.isBefore(cached.date) &&
                now.difference(cached.date) <= const Duration(seconds: 30)
            ? cached
            : await (snapshot.isLoading
                  ? ref.read(networkBriefProvider.future)
                  : ref.refresh(networkBriefProvider.future));
        if (!active()) return null;
        answer = result == null
            ? 'Connect to a Buzz community for its network briefing.'
            : _summary(result, names);
        if (result != null) {
          lookup = (action: HomeConversationAction.briefing, query: null);
          summaryForConversation = _summary(result, const {});
        }
      } catch (_) {
        if (active()) {
          note.value = 'I couldn’t load the network briefing.';
        }
        return null;
      }
    case HomeConversationAction.search:
      progress.value = 'Searching Buzz…';
      try {
        final hits = await searchRelayMessages(
          ref.read(relaySessionProvider.notifier),
          reply.query!,
        );
        if (!active()) return null;
        lookup = (action: HomeConversationAction.search, query: reply.query);
        final matches = <({String excerpt, String? channel})>[];
        for (final hit in hits.take(shareRelayContext ? 4 : 2)) {
          final text = messagePreviewSource(
            hit.content,
            maxLines: 2,
          ).replaceAll(RegExp(r'\s+'), ' ').trim().characters;
          if (text.isEmpty) continue;
          matches.add((
            excerpt: text.length > 180 ? '${text.take(179)}…' : text.toString(),
            channel: names[hit.channelId],
          ));
        }
        excerpts = matches.map((match) => match.excerpt).toList();
        final snippets = matches
            .take(2)
            .map(
              (match) => match.channel == null
                  ? match.excerpt
                  : 'In ${match.channel}: ${match.excerpt}',
            );
        if (hits.isEmpty) {
          answer = 'I couldn’t find matching messages in Buzz.';
        } else {
          final conversations = {for (final hit in hits) hit.channelId};
          final spread =
              !conversations.contains(null) && conversations.length > 1
              ? ' across ${conversations.length} conversations'
              : '';
          summaryForConversation = hits.length == 1
              ? 'I found one matching message in Buzz.'
              : 'I found ${hits.length} matching messages$spread.';
          answer = [summaryForConversation, ...snippets].join('\n\n');
        }
      } catch (_) {
        if (active()) note.value = 'I couldn’t search Buzz right now.';
        return null;
      }
    case HomeConversationAction.reply:
    case HomeConversationAction.clarify:
      answer = reply.text;
    case HomeConversationAction.agents:
      if (_navigationPrefix.hasMatch(lower)) {
        open((destination: HomeDestination.agents, query: reply.query));
        return null;
      }
      answer = 'I can open the Agents screen if you ask me to.';
  }

  return (
    answer: answer,
    summaryForConversation: summaryForConversation,
    lookup: lookup,
    excerpts: excerpts,
  );
}
