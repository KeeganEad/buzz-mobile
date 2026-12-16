import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/forward/forward_snapshot.dart';
import '../../../shared/profile/user_cache_provider.dart';
import '../../../shared/profile/user_profile.dart';
import '../../../shared/theme/theme.dart';
import '../channel_management_provider.dart';
import '../channels_provider.dart';
import '../compose_bar.dart';
import '../mentions/mention_candidates.dart';
import '../mentions/mention_candidates_provider.dart';
import 'forward_models.dart';
import 'forward_prefill.dart';

/// The sentence shown when a forward carries a private message somewhere
/// else, or null when nothing leaves where it was readable.
///
/// [sourcePrivate] is whether people outside the source can't read it. The
/// audience is everyone in a channel, else the people it is addressed to.
String? forwardDisclosure({
  required bool sourcePrivate,
  required String sourceChannelId,
  required ForwardTarget target,
}) {
  if (!sourcePrivate) return null;
  final audience = switch (target) {
    ForwardConversationTarget(:final conversation) =>
      conversation.id == sourceChannelId
          ? null
          : switch (conversation.kind) {
              ForwardConversationKind.channel =>
                'Everyone in ${conversation.label}',
              ForwardConversationKind.dm => conversation.label,
              ForwardConversationKind.solo => 'The recipients',
            },
    ForwardPeopleTarget() => target.label,
    ForwardNewSoloTarget() => 'The recipients',
  };
  return audience == null
      ? null
      : '$audience will be able to read this message, even if they can’t '
            'see where it came from.';
}

/// The people a note can mention for [target], with the sender among them.
List<ChannelMember> forwardNoteMembers(
  WidgetRef ref,
  ForwardTarget target,
  String? me,
) {
  ChannelMember member(String pubkey, {bool agent = false, String? name}) =>
      ChannelMember(
        pubkey: pubkey,
        role: agent ? 'bot' : 'member',
        joinedAt: DateTime(2026),
        displayName: name,
      );
  return switch (target) {
    ForwardConversationTarget(:final conversation) =>
      ref.watch(channelMembersProvider(conversation.id)).value ??
          ref
              .read(channelsProvider.notifier)
              .cachedMembersForChannel(conversation.id),
    ForwardPeopleTarget(:final people) => [
      if (me != null) member(me),
      for (final p in people) member(p.pubkey, agent: p.isAgent, name: p.label),
    ],
    ForwardNewSoloTarget(:final agent) => [
      if (me != null) member(me),
      member(agent.pubkey, agent: true, name: agent.label),
    ],
  };
}

/// The note step: who it goes to, what is forwarded, and the composer for an
/// optional note. Sending is the composer's send button.
class ForwardNote extends HookConsumerWidget {
  const ForwardNote({
    super.key,
    required this.target,
    required this.snapshot,
    required this.draftKey,
    required this.disclosure,
    required this.error,
    required this.onSend,
    required this.onChangeTarget,
    required this.me,
  });

  final ForwardTarget target;
  final ForwardSnapshot snapshot;

  /// The composer's draft key. Its mention scope is registered under it.
  final String draftKey;
  final String? disclosure;
  final String? error;
  final ComposeBarOnSend onSend;

  /// Null while a send is in flight.
  final VoidCallback? onChangeTarget;
  final String? me;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final members = forwardNoteMembers(ref, target, me);
    // Who the note starts by mentioning is settled at the pick; their names
    // follow the profile cache, so a cold cache doesn't post a key.
    final addressed = useMemoized(() => forwardNotePrefill(ref, target, me), [
      target.key,
    ]);
    final profiles = addressed == null
        ? const <String, UserProfile>{}
        : ref.watch(userCacheProvider);
    final prefill = addressed == null
        ? null
        : [
            for (final member in addressed)
              memberMentionCandidate(
                member,
                userCache: profiles,
                ownerByAgentPubkey: const {},
              ),
          ];
    final scopes = ref.read(mentionScopesProvider.notifier);
    final signature = [for (final m in members) m.pubkey].join(',');
    useEffect(() {
      // Providers can't change while the tree builds.
      final frame = WidgetsBinding.instance;
      frame.addPostFrameCallback((_) => scopes.set(draftKey, members));
      return null;
    }, [draftKey, signature]);
    useEffect(
      () =>
          () => Future.microtask(() => scopes.clear(draftKey)),
      [draftKey],
    );

    final colors = context.colors;
    final lines = snapshot.content.trim();
    return Padding(
      padding: EdgeInsets.only(bottom: MediaQuery.viewInsetsOf(context).bottom),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Flexible(
            child: SingleChildScrollView(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: Grid.gutter,
                    ),
                    child: Row(
                      children: [
                        Text(
                          'To: ',
                          style: context.textTheme.bodyLarge?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        Expanded(
                          child: Text(
                            target.label,
                            key: const Key('forward-destination'),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: context.textTheme.bodyLarge,
                          ),
                        ),
                        TextButton(
                          key: const Key('forward-change-destination'),
                          onPressed: onChangeTarget,
                          child: const Text('Change'),
                        ),
                      ],
                    ),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(
                      Grid.gutter,
                      Grid.half,
                      Grid.gutter,
                      Grid.xs,
                    ),
                    child: DecoratedBox(
                      key: const Key('forward-preview'),
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerHighest,
                        borderRadius: BorderRadius.circular(Radii.container),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.all(Grid.twelve),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              snapshot.workflow
                                  ? 'Workflow'
                                  : snapshot.authorName,
                              style: context.textTheme.labelLarge?.copyWith(
                                color: colors.onSurfaceVariant,
                              ),
                            ),
                            const SizedBox(height: Grid.half),
                            Text(
                              lines.isEmpty ? 'Attachment' : lines,
                              maxLines: 4,
                              overflow: TextOverflow.ellipsis,
                              style: context.textTheme.bodyMedium,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                  if (disclosure != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Grid.gutter,
                        0,
                        Grid.gutter,
                        Grid.xs,
                      ),
                      child: Text(
                        disclosure!,
                        key: const Key('forward-disclosure'),
                        style: context.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                      ),
                    ),
                  if (error != null)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(
                        Grid.gutter,
                        0,
                        Grid.gutter,
                        Grid.xs,
                      ),
                      child: Text(
                        error!,
                        key: const Key('forward-error'),
                        style: context.textTheme.bodySmall?.copyWith(
                          color: colors.error,
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          ComposeBar(
            channelId: draftKey,
            hintText: 'Add a note (optional)',
            draftMembers: members,
            optionalNote: true,
            prefillMentions: prefill,
            onSend: onSend,
          ),
        ],
      ),
    );
  }
}
