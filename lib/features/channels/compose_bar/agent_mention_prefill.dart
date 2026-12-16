part of '../compose_bar.dart';

/// The viewer's latest message among [messages], with the pubkeys it notified.
///
/// [messages] are what the conversation displays, oldest first: deleted
/// messages are already gone, and the channel and thread views break
/// same-second ties differently, so the last own message in that order is the
/// one the viewer sees as latest.
///
/// Only notifying `p` tags count: `mention` reference tags never notified
/// anyone, so they are not carried forward.
({String messageId, List<String> pubkeys})? latestOwnMessageMentions(
  List<TimelineMessage> messages, {
  required String? viewer,
}) {
  final latest = latestOwnTimelineMessage(messages.reversed, viewer: viewer);
  if (latest == null) return null;
  final me = latest.pubkey.toLowerCase();
  final pubkeys = <String>[];
  for (final tag in latest.tags) {
    if (tag.length < 2 || tag[0] != 'p') continue;
    final pubkey = tag[1].toLowerCase();
    if (pubkey != me && !pubkeys.contains(pubkey)) pubkeys.add(pubkey);
  }
  return (messageId: latest.id, pubkeys: pubkeys);
}

/// The viewer's own agent that alone wrote the thread level [messages] show,
/// keyed by its head [headId] so the agent's later replies keep the key.
///
/// [messages] must be the whole level, head first: the head and its direct
/// replies. Replies nested under those are another level and don't count.
/// Any other author, including another agent, means no agent: the viewer's
/// latest message, if any, decides instead.
({String messageId, List<String> pubkeys})? agentOnlyThreadMentions(
  List<TimelineMessage> messages, {
  required String headId,
  required Set<String> ownAgents,
}) {
  final head = messages.firstOrNull;
  if (head == null || head.id != headId) return null;
  final agent = head.pubkey.toLowerCase();
  if (!ownAgents.contains(agent)) return null;
  if (messages.any((message) => message.pubkey.toLowerCase() != agent)) {
    return null;
  }
  return (messageId: head.id, pubkeys: [agent]);
}

/// Messages [latestOwnTimelineMessage] has checked, counted in debug builds
/// only, so tests can confirm when the scan runs.
@visibleForTesting
int debugLatestOwnMessageChecks = 0;

TimelineMessage? latestOwnTimelineMessage(
  Iterable<TimelineMessage> newestFirst, {
  required String? viewer,
}) {
  final me = viewer?.toLowerCase();
  if (me == null || me.isEmpty) return null;
  return newestFirst.where((message) {
    assert(() {
      debugLatestOwnMessageChecks++;
      return true;
    }());
    return !message.isSystem && message.pubkey.toLowerCase() == me;
  }).firstOrNull;
}

/// Prefills an empty composer with the agents the viewer's latest message in
/// this conversation notified, matching desktop's "remember mentioned agents".
/// With [threadHeadId], [scopeMessages] are that head's whole level, and a
/// level the viewer hasn't written in prefills their agent if it alone wrote
/// there (see [agentOnlyThreadMentions]).
///
/// [fixed], when set, is the prefill instead, whoever it names, with no
/// message behind it (Forward's note into a Solo chat).
///
/// The prefill is not a draft: [prefillText] holds it so the draft saver skips
/// it until the viewer edits. Any edit ends the prefill for that message, so a
/// removed agent stays removed until the composer is shown again or the
/// viewer's latest message changes (as after a send).
void _useAgentMentionPrefill({
  required WidgetRef ref,
  required String channelId,
  required List<TimelineMessage>? scopeMessages,
  required String? threadHeadId,
  required String draftKey,
  required _MarkdownEditingController controller,
  required ObjectRef<String?> prefillText,
  required ObjectRef<bool> isModifyingText,
  required bool hasAttachments,
  List<MentionCandidate>? fixed,
}) {
  final viewer = ref.watch(currentPubkeyProvider);
  // `value` keeps the last list while a reconnect reloads it, so an untouched
  // prefill isn't taken back meanwhile.
  final ownAgents = threadHeadId == null
      ? null
      : ref.watch(ownedAgentDirectoryProvider).value;
  // The composer rebuilds on every keystroke; rescan only when the loaded
  // messages, the viewer or their agents change.
  // By key alone: a label that changes later relabels an untouched prefill
  // through `agentsKey`, while a settled one stays settled.
  final fixedKey = fixed?.map((c) => c.pubkey).join(',');
  final source = useMemoized(() {
    if (fixed != null) {
      return (
        messageId: 'fixed:$fixedKey',
        pubkeys: [for (final c in fixed) c.pubkey],
      );
    }
    if (scopeMessages == null) return null;
    final own = latestOwnMessageMentions(scopeMessages, viewer: viewer);
    if (own != null || threadHeadId == null || ownAgents == null) return own;
    return agentOnlyThreadMentions(
      scopeMessages,
      headId: threadHeadId,
      ownAgents: {for (final agent in ownAgents) agent.pubkey.toLowerCase()},
    );
  }, [scopeMessages, viewer, threadHeadId, ownAgents, fixedKey]);
  // Current members only: an agent that has left is not carried forward.
  final members = fixed != null || source == null || source.pubkeys.isEmpty
      ? null
      : ref.watch(channelMembersProvider(channelId)).asData?.value;
  // The composer rebuilds on every keystroke; look the agents up in the
  // roster only when it or the source changes. The first entry for a key
  // wins, as in the mention chooser.
  final sourceMembers = useMemoized(() {
    final found = <String, ChannelMember>{};
    if (members == null) return found;
    final wanted = source!.pubkeys.toSet();
    for (final member in members) {
      final pubkey = member.pubkey.toLowerCase();
      if (wanted.contains(pubkey)) found.putIfAbsent(pubkey, () => member);
      if (found.length == wanted.length) break;
    }
    return found;
  }, [members, source]);
  final agents = <MentionCandidate>[...?fixed];
  if (members != null) {
    final userCache = ref.watch(userCacheProvider);
    final ownerByAgentPubkey =
        ref.watch(agentOwnersProvider).asData?.value ?? const {};
    for (final pubkey in source!.pubkeys) {
      final member = sourceMembers[pubkey];
      if (member == null) continue;
      final candidate = memberMentionCandidate(
        member,
        userCache: userCache,
        ownerByAgentPubkey: ownerByAgentPubkey,
      );
      if (candidate.isAgent) agents.add(candidate);
    }
  }
  final agentsKey = agents.map((a) => '${a.pubkey}:${a.label}').join(',');
  // The message whose prefill the viewer has settled, by editing or removing.
  final settledFor = useRef<String?>(null);

  // An edit away from the prefill makes the text the viewer's own draft.
  useEffect(() {
    void listener() {
      final prefill = prefillText.value;
      if (prefill == null || controller.text == prefill) return;
      prefillText.value = null;
      settledFor.value = source?.messageId;
    }

    controller.addListener(listener);
    return () => controller.removeListener(listener);
  }, [controller, source?.messageId]);

  useEffect(() {
    final prefill = prefillText.value;
    // The latest message has no agents to carry over (or they all left): take
    // back an untouched prefill, which describes an older message. While the
    // members are still loading, nothing is known yet, so leave it.
    final noAgents =
        source == null ||
        source.pubkeys.isEmpty ||
        (members != null && agents.isEmpty);
    if (noAgents) {
      if (prefill != null && controller.text == prefill) {
        prefillText.value = null;
        isModifyingText.value = true;
        try {
          controller.replaceDraft(TextEditingValue.empty, mentions: const []);
        } finally {
          isModifyingText.value = false;
        }
      }
      return null;
    }
    if (agents.isEmpty || settledFor.value == source.messageId) return null;
    // Fill only an empty composer, or replace this hook's own prefill.
    if (hasAttachments ||
        (controller.text.isNotEmpty && controller.text != prefill)) {
      return null;
    }
    // Each agent is one chip bound to its key; namesakes both read their
    // plain name and are told apart on the wire at send.
    final buffer = StringBuffer();
    final bindings = <_ComposerMention>[];
    for (final agent in agents) {
      final start = buffer.length;
      buffer.write('@${agent.label} ');
      bindings.add(
        _ComposerMention(
          start: start,
          end: start + 1 + agent.label.length,
          candidate: agent,
        ),
      );
    }
    final text = buffer.toString();
    // Namesake agents read the same text, so the same text is not the same
    // prefill: the keys and their places must match too.
    if (text == controller.text &&
        listEquals(
          [for (final m in controller.bindings) (m.start, m.end, m.pubkey)],
          [for (final m in bindings) (m.start, m.end, m.pubkey)],
        )) {
      return null;
    }
    prefillText.value = text;
    isModifyingText.value = true;
    try {
      controller.replaceDraft(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        ),
        mentions: bindings,
      );
    } finally {
      isModifyingText.value = false;
    }
    return null;
  }, [source?.messageId, agentsKey, members == null, draftKey, hasAttachments]);
}
