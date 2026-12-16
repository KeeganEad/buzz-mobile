import 'package:buzz/shared/widgets/feedback_snackbar.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/me/me_assistant_names.dart';
import '../../../shared/me/me_assistants.dart';
import '../../../shared/me/me_agent_change.dart';
import '../../../shared/me/me_sync.dart';
import '../../../shared/mentions/agent_identity_provider.dart';
import '../../../shared/profile/user_cache_provider.dart';
import '../../../shared/relay/relay.dart';
import '../../../shared/theme/theme.dart';
import '../../../shared/theme/buzz_icons.dart';
import '../../../shared/widgets/avatar_image.dart';
import '../../../shared/widgets/frosted_app_bar.dart';
import '../../../shared/widgets/modal_presentation.dart';
import '../channel_management_provider.dart';
import '../../../shared/relay/channel_event_order.dart';
import 'me_assistant_picker_sheet.dart';
import 'me_settings_sheet.dart';
import 'solo_audience.dart';
import '../../../shared/drafts/compose_drafts_provider.dart';
import '../compose_bar.dart';

/// Resolves a remembered choice or the assistant already used in a synced chat.
/// Ambiguous chats require a choice instead of silently picking another agent.
String? resolveMeAssistant({
  required String? selected,
  required Set<String> available,
  required String viewer,
  required List<NostrEvent> messages,
}) {
  if (selected != null) return available.contains(selected) ? selected : null;
  if (available.length == 1) return available.single;
  final sent =
      messages
          .where(
            (event) =>
                event.pubkey == viewer &&
                EventKind.channelMessageEventKinds.contains(event.kind),
          )
          .toList()
        ..sort((a, b) => compareChannelTimelineEventsChronologically(b, a));
  for (final event in sent) {
    final recipients = event.tags
        .where((tag) => tag.length > 1 && tag[0] == 'p')
        .map((tag) => tag[1])
        .where(available.contains)
        .toSet();
    if (recipients.length == 1) return recipients.single;
    if (recipients.length > 1) return null;
  }
  return null;
}

final _savedAssistantProvider = Provider.autoDispose.family<String?, String>(
  (ref, key) => ref.watch(meSyncProvider).prefs?.getString(key),
);

/// Header avatar and persistent mobile selection for a personal chat.
({
  String? selected,
  String name,
  Future<void> Function({MeSettingsPresenter? present})? openPicker,
  IosNavigationAction nativeAction,
  Widget action,
  Widget? pendingNotice,
  ComposerAudience? audience,
})
useMeChatAssistant(
  BuildContext context,
  WidgetRef ref, {
  required bool enabled,
  required String channelId,
  required String? initial,
  required List<NostrEvent> messages,
  List<String>? restored,
  bool historyLoading = false,
}) {
  final sync = enabled ? ref.watch(meSyncProvider) : null;
  final key = sync == null
      ? ''
      : 'me-assistant:${sync.community}:${sync.pubkey}:$channelId';
  final saved = enabled ? ref.watch(_savedAssistantProvider(key)) : null;
  final container = ProviderScope.containerOf(context, listen: false);
  final busy = useState(false);
  final inventory = enabled ? ref.watch(meAssistantsProvider) : null;
  final roster = enabled ? ref.watch(channelMembersProvider(channelId)) : null;
  final ready = inventory?.hasValue == true && roster?.hasValue == true;
  final agents = inventory?.value ?? const <AgentDirectoryEntry>[];
  final members = roster?.value ?? const [];
  final available = {
    for (final agent in agents)
      if (members.any((member) => member.pubkey == agent.pubkey)) agent.pubkey,
  };
  final history = useMemoized(SoloRecipientHistory.new, [
    key,
    available.join(','),
  ]);
  final headerPick = saved ?? initial;
  final hasHeaderPick = headerPick != null && available.contains(headerPick);
  final recent = useMemoized(
    () => sync == null || available.isEmpty || hasHeaderPick
        ? const <NostrEvent>[]
        : history.update(messages, sync.pubkey, available),
    [history, messages, hasHeaderPick],
  );
  final selected = useMemoized(
    () => resolveMeAssistant(
      selected: headerPick,
      available: available,
      viewer: sync?.pubkey ?? '',
      messages: recent,
    ),
    [key, saved, initial, available.join(','), messages],
  );
  // A pick whose agents have all left the chat falls back to the seed, so
  // the stack never shows empty while the chat still has agents.
  final draftKey = composeDraftKey(channelId);
  void pickToolbar(List<String> next) {
    container.read(soloToolbarPickProvider(channelId).notifier).set(next);
    // A standalone header has no mounted composer to update.
    if (!container.exists(composeDraftsProvider)) return;
    final drafts = container.read(composeDraftsProvider.notifier);
    final draft = drafts.draftFor(draftKey);
    if (draft == null || draft.outboxId != null) return;
    drafts.save(
      key: draftKey,
      channelId: channelId,
      text: draft.text,
      mentions: draft.mentions,
      mentionsInvalid: draft.mentionsInvalid,
      soloToolbar: next,
    );
  }

  final livePick = enabled
      ? ref.watch(soloToolbarPickProvider(channelId))
      : null;
  final savedPick = restored ?? livePick;
  final pick = [
    for (final key in savedPick ?? const <String>[])
      if (available.contains(key)) key,
  ];
  final hasPick = pick.isNotEmpty || savedPick?.isEmpty == true;
  // Follow new history only until a pick or a draft owns the selection.
  final seed = useMemoized(
    () => sync == null || hasPick
        ? const <String>[]
        : seedSoloToolbar(
            messages: recent,
            viewer: sync.pubkey,
            available: available,
            main: selected,
          ),
    [messages, available.join(','), selected, key, hasPick],
  );
  final profile = enabled && selected != null
      ? ref.watch(userCacheProvider)[selected] ??
            ref.read(userCacheProvider.notifier).get(selected)
      : null;
  MeAgentChange? pending;
  if (sync != null) {
    try {
      pending = MeAgentChange.pending(sync, channelId);
    } catch (_) {
      // The action surfaces an unreadable journal without crashing the chat.
    }
  }
  // The owner's inventory name outranks the agent's self-published profile.
  // Only Solo reads these names; other chats must not watch every profile.
  final names = enabled
      ? watchMeAssistantNames(ref, agents, saved: [selected, pending?.agent])
      : null;
  // A known agent outside the inventory, such as an archived one, is labeled
  // against the live agents so it never reads as a live namesake.
  bool named(String pubkey) =>
      names != null &&
      (agents.any((agent) => agent.pubkey == pubkey) ||
          ref.read(userCacheProvider)[pubkey]?.displayName?.trim().isNotEmpty ==
              true);
  final name = selected != null && named(selected)
      ? names!.labelFor(selected)
      : profile?.displayName;
  final avatarInitial = name?.trim().isNotEmpty == true
      ? name!.trim()[0].toUpperCase()
      : profile?.initial ?? '?';
  String agentName(String pubkey) {
    if (named(pubkey)) return names!.labelFor(pubkey);
    return pubkey.length > 12
        ? '${pubkey.substring(0, 8)}…${pubkey.substring(pubkey.length - 4)}'
        : pubkey;
  }

  final pendingName = pending == null ? null : agentName(pending.agent);
  final label = pendingName != null
      ? 'Pending agent change: $pendingName'
      : selected == null
      ? 'Choose an agent'
      : 'Change agent: ${name ?? 'Agent'}';
  Future<void> choose({MeSettingsPresenter? present}) async {
    if (busy.value || sync == null) return;
    busy.value = true;
    try {
      var intent = MeAgentChange.pending(sync, channelId);
      if (intent != null) {
        final intentName = agentName(intent.agent);
        final resume = await showDialog<String>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Finish changing your agent?'),
            content: Text(
              'Your choice of $intentName is saved. Resume to finish selecting this agent. Discarding the choice keeps any access already granted.',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(context, 'later'),
                child: const Text('Later'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, 'resume'),
                child: const Text('Resume'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(context, 'discard'),
                child: const Text('Discard choice'),
              ),
            ],
          ),
        );
        if (!context.mounted) return;
        if (resume == 'discard') {
          await intent.discard(sync, channelId);
          return;
        }
        if (resume != 'resume') return;
      } else {
        final picked = present != null
            ? await present(
                'Agent',
                (onSelected) => MeAssistantPickerSheet(
                  selected: selected,
                  onSelected: onSelected,
                ),
              )
            : await showBuzzModalBottomSheet<String>(
                context: context,
                title: 'Agent',
                isScrollControlled: true,
                showDragHandle: true,
                builder: (_) => MeAssistantPickerSheet(selected: selected),
              );
        if (picked == null || !context.mounted) return;
        intent = MeAgentChange.create(sync, channelId, picked);
      }
      final picked = intent.agent;
      await intent.complete(
        sync,
        channelId,
        ensureMembership: () async {
          ref.invalidate(meAssistantsProvider);
          final current = await ref.read(meAssistantsProvider.future);
          sync.check();
          if (!current.any((agent) => agent.pubkey == picked)) {
            throw StateError('This agent is no longer available.');
          }
          ref.invalidate(channelMembersProvider(channelId));
          final members = await ref.read(
            channelMembersProvider(channelId).future,
          );
          sync.check();
          if (!members.any((member) => member.pubkey == picked)) {
            await ref
                .read(channelActionsProvider)
                .addMembers(channelId: channelId, pubkeys: [picked]);
            ref.invalidate(channelMembersProvider(channelId));
          }
        },
      );
      container.invalidate(_savedAssistantProvider(key));
      // The header's agent becomes who the composer addresses.
      pickToolbar([picked]);
    } catch (error) {
      if (context.mounted) {
        ScaffoldMessenger.of(context).showFeedbackSnackBar(
          SnackBar(
            content: Text(error.toString().replaceFirst('Bad state: ', '')),
          ),
          kind: ToastKind.error,
        );
      }
    } finally {
      if (context.mounted) busy.value = false;
    }
  }

  final audience = !enabled || sync == null
      ? null
      : ComposerAudience(
          loading: !ready || (historyLoading && !hasPick && !hasHeaderPick),
          agents: [
            for (final agent in agents)
              if (available.contains(agent.pubkey))
                ComposerAudienceAgent(
                  pubkey: agent.pubkey,
                  label: agentName(agent.pubkey),
                  avatarUrl:
                      agent.avatarUrl ??
                      ref.read(userCacheProvider)[agent.pubkey]?.avatarUrl,
                ),
          ],
          toolbar: hasPick
              ? pick
              : [
                  for (final key in seed)
                    if (available.contains(key)) key,
                ],
          onToolbarChanged: pickToolbar,
        );
  return (
    audience: audience,
    selected: selected,
    openPicker: busy.value ? null : choose,
    name: pendingName ?? name ?? 'Choose an agent',
    pendingNotice: pendingName == null
        ? null
        : Semantics(
            liveRegion: true,
            child: TextButton.icon(
              onPressed: busy.value ? null : choose,
              icon: const Icon(BuzzIcons.clock),
              label: Text('Finish choosing $pendingName'),
            ),
          ),
    nativeAction: IosNavigationAction(
      label: label,
      symbol: 'person.crop.circle',
      sharesBackground: false,
      avatarIdentity: selected,
      avatarIsAgent: selected != null,
      imageUrl: profile?.avatarUrl,
      avatarInitial: avatarInitial,
      onPressed: busy.value ? null : choose,
    ),
    action: IconButton(
      key: const ValueKey('me-assistant-button'),
      tooltip: label,
      onPressed: busy.value ? null : choose,
      icon: AvatarImage(
        imageUrl: profile?.avatarUrl,
        radius: 16,
        isAgent: selected != null,
        backgroundColor: context.controlSurface,
        fallback: selected == null
            ? const Icon(BuzzIcons.plus, size: 20)
            : Text(avatarInitial),
      ),
    ),
  );
}
