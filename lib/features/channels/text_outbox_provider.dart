import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/auth/auth_provider.dart';
import '../../shared/community/community_provider.dart';
import '../../shared/me/me_assistants.dart';
import '../../shared/drafts/compose_drafts_provider.dart';
import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/mentions/mention_tags.dart';
import '../../shared/outbox/text_outbox_store.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/profile/user_profile.dart';
import '../../shared/relay/relay.dart';
import '../../shared/share/share_suggestions.dart';
import 'channel.dart';
import 'channel_typing_provider.dart';
import 'composer_send_origin.dart';
import 'channel_management_provider.dart';
import 'channels_provider.dart';
import 'message_mention_pubkeys.dart';
import 'send_message_provider.dart';
import 'text_outbox_delivery.dart';
import 'solo_queue_store.dart';
import 'solo_follow_ups.dart';
import 'compose_bar.dart';
import 'mentions/mention_candidates.dart';
import 'mentions/mention_ranking.dart';
import 'agent_activity/observer_subscription.dart';

/// Whether this client has the native backup-excluded outbox directory.
final textOutboxSupportedProvider = Provider<bool>(
  (_) => Platform.isIOS || Platform.isAndroid,
);

/// The active saved membership authorized to enqueue and deliver text.
final textOutboxScopeProvider = Provider<TextOutboxScope?>((ref) {
  final active = ref.watch(activeCommunityProvider).value;
  final config = ref.watch(relayConfigProvider);
  final pubkey = ref.watch(myPubkeyProvider);
  if (active == null ||
      pubkey == null ||
      !config.isSameCommunity(
        RelayConfig(baseUrl: active.relayUrl, nsec: active.nsec),
      )) {
    return null;
  }
  final communities = ref.watch(communityListProvider).value;
  if (communities?.any(
        (item) => item.id == active.id && item.nsec == active.nsec,
      ) !=
      true) {
    return null;
  }
  return (communityId: active.id, pubkey: pubkey);
});

final _outboxChangesProvider = StreamProvider.autoDispose<int>((ref) {
  return ref.watch(textOutboxStoreProvider).changes;
});

/// The scope's recoverable text, updated after each durable change.
final textOutboxMessagesProvider = FutureProvider.autoDispose
    .family<List<TextOutboxMessage>, TextOutboxScope>((ref, scope) {
      ref.watch(_outboxChangesProvider);
      return ref.read(textOutboxStoreProvider).list(scope);
    });

/// Enqueues the settled composer payload and checks that it still belongs to
/// the active community. A local write failure propagates to the composer.
final queueConversationTextProvider = Provider(
  (ref) =>
      ({
        required TextOutboxScope? scope,
        required String id,
        required String channelId,
        required Channel? channel,
        required String text,
        required String content,
        required List<String> recipients,
        required List<List<String>> tags,
        String? parentId,
        String? rootId,
        bool personal = false,
        List<String> implicitSoloAgents = const [],
        NostrEvent? possiblySent,
      }) async {
        if (scope == null || ref.read(textOutboxScopeProvider) != scope) {
          throw ActiveCommunityChangedError('Queued send changed communities.');
        }
        // A possibly delivered event is republished as signed, so its row
        // keeps the recipients it was signed with. Any other DM row keeps
        // its partners and typed mentions, and this build decides its tags
        // when it's signed, from the same rule as a live send.
        final dmPartners = possiblySent == null && channel?.isDm == true
            ? [
                for (final partner in dmParticipantPubkeys(
                  channel!,
                  _queuedDmRoster(ref, channelId),
                ))
                  if (partner.toLowerCase() != scope.pubkey.toLowerCase())
                    partner.toLowerCase(),
              ]
            : null;
        // The recipients a build from main sends as is after a rollback:
        // the same rule, decided now from what the app holds. Signing
        // rewrites them to the signed tags.
        final resolved = possiblySent != null
            ? readMentionTags(possiblySent.tags).mentions
            : dmPartners != null
            ? messageMentionPubkeys(
                senderPubkey: scope.pubkey,
                explicitMentions: recipients,
                dmPartners: dmPartners,
                knownAgentPubkeys: () => readSendAgentPubkeys(ref),
                profiles: () => ref.read(userCacheProvider),
              )
            : recipients;
        try {
          await ref
              .read(textOutboxStoreProvider)
              .enqueue(
                scope,
                id,
                (
                  channelId: channelId,
                  parentId: parentId,
                  rootId: rootId,
                  text: text,
                  content: content,
                  recipients: resolved,
                  tags: tags,
                  implicitSoloAgents: implicitSoloAgents,
                  personal: personal,
                  dmPartners: dmPartners,
                  // Typed mentions, plus a 1:1 partner already known to be an
                  // agent, so a restart before the directory loads keeps its wake.
                  // A partner tagged only because its profile was missing or
                  // undecided isn't kept: signing decides that again from the
                  // profile it has then.
                  mentions: dmPartners == null
                      ? null
                      : [
                          ...recipients,
                          ?dmKnownAgentPartner(
                            dmPartners,
                            alreadyTagged: {
                              for (final pubkey in recipients)
                                pubkey.toLowerCase(),
                            },
                            knownAgentPubkeys: () => readSendAgentPubkeys(ref),
                            profiles: () => ref.read(userCacheProvider),
                          ),
                        ],
                ),
                ordered: ComposerSendOrigin.orderedSend,
                possiblySent: possiblySent,
              );
        } catch (error) {
          debugPrint('Could not commit a queued send: ${error.runtimeType}');
          throw StateError(
            'Couldn’t save this message on your device. Try again.',
          );
        }
      },
);

final _retryOrderedText =
    NotifierProvider<_RetryOrderedText, (String, SoloQueueStore?, String)?>(
      _RetryOrderedText.new,
    );

class _RetryOrderedText extends Notifier<(String, SoloQueueStore?, String)?> {
  @override
  (String, SoloQueueStore?, String)? build() => null;
  @override
  bool updateShouldNotify(
    (String, SoloQueueStore?, String)? previous,
    (String, SoloQueueStore?, String)? next,
  ) => true;
  void retry(String channel, SoloQueueStore? queue, String id) =>
      state = (channel, queue, id);
}

void retryOrderedText(
  WidgetRef ref,
  TextOutboxScope scope,
  String channel,
  String id, {
  bool ordered = true,
}) {
  final membership = channelMembersProvider(channel);
  if (ref.exists(membership)) {
    final current = ref.read(membership);
    if (current.hasError && !current.isLoading) ref.invalidate(membership);
  }
  if (!ordered) {
    ref.read(_retryOrderedText.notifier).retry(channel, null, id);
    return;
  }
  final origin = ref.read(relayConfigProvider).baseUrl;
  final queue = ref.read(soloQueueStore('$origin/${scope.pubkey}/$channel'));
  queue.retryNames();
  ref.read(_retryOrderedText.notifier).retry(channel, queue, id);
}

// Retain the roster only while a closed chat has a pending reservation.
// The final publish check must observe the same membership and names.
class _RecoveryDirectory {
  _RecoveryDirectory(Ref ref, String channel, VoidCallback wake) {
    void changed() {
      version = Object();
      scheduleMicrotask(wake);
    }

    roster = ref.listen(recoveryMembersProvider(channel), (before, after) {
      if (before?.error != after.error ||
          before?.value != after.value ||
          before?.isLoading != after.isLoading) {
        changed();
      }
    });
    List<ChannelMember>? indexed;
    var keys = <String>{};
    profiles = ref.listen(userCacheProvider, (before, after) {
      final members = roster.read().value;
      if (members == null) return;
      if (!identical(indexed, members)) {
        indexed = members;
        keys = members.map((m) => m.pubkey).toSet();
      }
      final updates = ref.read(userCacheProvider.notifier).changedNames;
      if (updates == null || updates.any(keys.contains)) changed();
    });
  }
  Timer? retry;
  int seconds = 2;
  Object version = Object();
  List<String> missing = const [];
  late final ProviderSubscription<AsyncValue<List<ChannelMember>>> roster;
  late final ProviderSubscription<Map<String, UserProfile>> profiles;
  void dispose() {
    retry?.cancel();
    roster.close();
    profiles.close();
  }
}

List<Set<String>?> _resolveEdits(
  (List<QueueRow>, List<MentionCandidate>, Set<String>?) input,
) {
  final (edits, candidates, uncertain) = input;
  return edits.map((row) {
    try {
      final args = (
        row['text'] as String,
        row['bindings'] as List? ?? const [],
        (row['editToolbar'] as List? ??
                row['implicit'] as List? ??
                ((row['mentions'] as List? ?? const []).isEmpty
                    ? [row['agent']]
                    : row['mentions'] as List))
            .whereType<String>()
            .toList(),
        candidates,
      );
      if (uncertain == null || uncertain.isNotEmpty) {
        try {
          return recoveredSoloRecipients(args, bindingsOnly: true);
        } on FormatException {
          if (uncertain == null) return null;
        }
      }
      return recoveredSoloRecipients(args)..addAll(uncertain);
    } on FormatException {
      return null;
    }
  }).toList();
}

/// Runs the outbox across conversations while the signed-in app is active.
final textOutboxRunnerProvider = Provider<void>((ref) {
  final store = ref.watch(textOutboxStoreProvider);
  var epoch = 0;
  var receipts = OutboxReceipts();
  var running = false;
  var requested = false;
  var disposed = false;
  var retrySeconds = 2;
  Timer? retry;
  TextOutboxScope? activeScope() =>
      disposed ||
          ref.read(authProvider).asData?.value.status !=
              AuthStatus.authenticated
      ? null
      : ref.read(textOutboxScopeProvider);

  ProviderSubscription<Set<(String, String)>>? observerChanges;
  final turns = <(String, String), Timer>{};
  final activity = <String, ProviderSubscription<List<TypingEntry>>>{};
  final attempted = <SoloQueueStore>{};
  final directories = <String, _RecoveryDirectory>{};
  const maxDirectories = 3;
  final backlog = <String>{};
  Timer? rotate;
  final ownership = <String, (Object, Future<void>)>{};
  final prepared = <String>{};
  var resolutions = Expando<(int, Object, Set<String>?)>();
  var checkGeneration = 0;
  late void Function() retryChecks;
  final waiting = <SoloQueueStore>{};
  late void Function() resume;
  void detach() {
    for (final queue in waiting) {
      queue.releaseListeners.remove(resume);
    }
    waiting.clear();
    for (final listener in activity.values) {
      listener.close();
    }
    activity.clear();
  }

  Future<void> drain() async {
    if (running || disposed || !requested) return;
    requested = false;
    final scope = activeScope();
    if (scope == null ||
        store.isRetiring(scope.communityId) ||
        ref.read(relaySessionProvider).status != SessionStatus.connected) {
      return;
    }
    final startEpoch = epoch;
    bool isCurrent() =>
        !disposed &&
        startEpoch == epoch &&
        activeScope() == scope &&
        !store.isRetiring(scope.communityId) &&
        ref.read(relaySessionProvider).status == SessionStatus.connected;
    detach();
    final usedDirectories = <String>{};
    final demand = <String>{};
    final usedOwnership = <String>{};
    // Closed chats share a small pool of history reads and live listeners.
    // Queue excess demand in arrival order, including across runner wakes.
    _RecoveryDirectory? acquire(String channel) {
      usedDirectories.add(channel);
      demand.add(channel);
      if (!directories.containsKey(channel)) {
        backlog.add(channel);
        if (directories.length >= maxDirectories || backlog.first != channel) {
          return null;
        }
        backlog.remove(channel);
        directories[channel] = _RecoveryDirectory(ref, channel, retryChecks);
      }
      final directory = directories[channel]!;
      final state = directory.roster.read();
      if (state.isLoading) return null;
      if (state.hasError) {
        if (directory.retry == null &&
            recoveryRosterRetry(0, state.error!) != null) {
          directory.retry = Timer(Duration(seconds: directory.seconds), () {
            directory.retry = null;
            if (!isCurrent() || !identical(directory, directories[channel])) {
              return;
            }
            final latest = directory.roster.read();
            if (latest.hasError && !latest.isLoading) {
              ref.invalidate(channelMembersProvider(channel));
            }
          });
          directory.seconds = (directory.seconds * 2).clamp(2, 60);
        }
        return null;
      }
      directory.retry?.cancel();
      directory.retry = null;
      directory.seconds = 2;
      return state.asData == null ? null : directory;
    }

    running = true;
    var needsRetry = false;
    try {
      final checked = <String, (SoloQueueStore, int, Object?)>{};
      bool idle(TextOutboxMessage message) {
        final last = checked[message.id];
        if (last != null &&
            (last.$1.writing ||
                last.$1.revision != last.$2 ||
                (last.$3 != null &&
                    directories[message.draft.channelId]?.version !=
                        last.$3))) {
          retryChecks();
          return false;
        }
        if (!isCurrent()) return false;
        final channel = message.draft.channelId;
        final keys = {
          ...message.draft.recipients,
          ...message.draft.implicitSoloAgents,
        };
        observerChanges ??= ref.listen(
          observerRelayProvider.select((s) => s.completedTurns),
          (_, completed) {
            if (completed.any(turns.containsKey)) retryChecks();
          },
        );
        final observer = ref.read(observerRelayProvider);
        var active = false;
        for (final key in keys) {
          final id = (channel, key);
          final frames = observer.framesByAgent[key];
          if (frames != null) {
            for (final frame in frames.reversed) {
              if (frame.channelId != channel) continue;
              if (frame.kind == 'turn_completed') {
                turns.remove(id)?.cancel();
                break;
              }
              if (frame.kind != 'turn_started' &&
                  frame.kind != 'turn_liveness') {
                continue;
              }
              final until = DateTime.tryParse(
                frame.timestamp,
              )?.add(const Duration(seconds: 25));
              final left = until?.difference(DateTime.now());
              if (left != null && left > Duration.zero) {
                turns.remove(id)?.cancel();
                turns[id] = Timer(left, () {
                  turns.remove(id);
                  if (!disposed) retryChecks();
                });
              }
              break;
            }
          }
          if (turns.containsKey(id)) active = true;
        }
        if (active) return false;
        final provider = channelTypingProvider(channel);
        final busy = ref
            .read(provider)
            .any(
              (entry) =>
                  entry.pubkey != scope.pubkey && keys.contains(entry.pubkey),
            );
        if (busy) {
          activity.putIfAbsent(
            channel,
            () => ref.listen(provider, (old, next) {
              if (old != null &&
                  old.any(
                    (entry) => !next.any((e) => e.pubkey == entry.pubkey),
                  )) {
                resume();
              }
            }),
          );
        }
        return !busy;
      }

      final delivery = TextOutboxDelivery(
        receipts: receipts,
        wake: () {
          if (isCurrent()) retryChecks();
        },
        retainDirectory: usedDirectories.add,
        membersReady: (message) {
          final draft = message.draft;
          if (draft.implicitSoloAgents.isEmpty &&
              ((!draft.personal && !message.ordered) ||
                  draft.recipients.isEmpty)) {
            return () => true;
          }
          final channel = draft.channelId;
          final directory = acquire(channel);
          if (directory == null) return null;
          final version = directory.version;
          bool current() =>
              isCurrent() &&
              identical(directories[channel], directory) &&
              version == directory.version &&
              !directory.roster.read().isLoading &&
              !directory.roster.read().hasError &&
              directory.roster.read().asData != null;
          if (message.signedEvent == null &&
              draft.implicitSoloAgents.isNotEmpty) {
            final id = message.id;
            usedOwnership.add(id);
            if (ownership[id]?.$1 != version) {
              prepared.remove(id);
              final result = verifyImplicitSoloAgents(
                draft.implicitSoloAgents,
                owns: (agent) {
                  ref.invalidate(meAssistantOwnershipProvider(agent));
                  return ref.read(meAssistantOwnershipProvider(agent).future);
                },
                isCurrent: current,
              );
              ownership[id] = (version, result);
              void ready() {
                if (ownership[id]?.$2 != result || !isCurrent()) return;
                prepared.add(id);
                retryChecks();
              }

              unawaited(
                result.then<void>(
                  (_) => ready(),
                  onError: (Object _) => ready(),
                ),
              );
            }
            if (!prepared.contains(id)) return null;
          }
          return current;
        },
        idle: idle,
        store: store,
        soloReady: (message) async {
          try {
            final origin = ref.read(relayConfigProvider).baseUrl;
            final queue = ref.read(
              soloQueueStore(
                '$origin/${scope.pubkey}/${message.draft.channelId}',
              ),
            );
            final keys = {
              ...message.draft.recipients,
              ...message.draft.implicitSoloAgents,
            };
            Object? checkedDirectory;
            Set<String>? resolve(QueueRow row) {
              final revision = queue.revision;
              final channel = message.draft.channelId;
              final directory = acquire(channel);
              if (directory == null) return null;
              final version = directory.version;
              checkedDirectory ??= version;
              final prior = resolutions[row];
              if (prior != null &&
                  prior.$1 == revision &&
                  prior.$2 == version) {
                return prior.$3;
              }
              final edits = [
                for (final edit in [...queue.rows, ?queue.editing])
                  if ((edit['held'] == true ||
                          edit['resolving'] == true ||
                          identical(edit, queue.editing)) &&
                      hasQueueMention(edit['text'] as String))
                    edit,
              ];
              for (final edit in edits) {
                resolutions[edit] = (revision, version, null);
              }
              final generation = checkGeneration;
              unawaited(() async {
                bool valid() =>
                    generation == checkGeneration &&
                    isCurrent() &&
                    queue.revision == revision &&
                    directory.version == version;
                try {
                  // Picked chips carry stable keys. If every edit is fully
                  // bound, a slow roster cannot change this decision.
                  if (edits.every(
                    (edit) => (edit['bindings'] as List?)?.isNotEmpty == true,
                  )) {
                    final fixed = await compute(_resolveEdits, (
                      edits,
                      const <MentionCandidate>[],
                      null,
                    ));
                    if (!valid()) return;
                    if (fixed.every((keys) => keys != null)) {
                      for (final (index, edit) in edits.indexed) {
                        resolutions[edit] = (revision, version, fixed[index]);
                      }
                      retryChecks();
                      return;
                    }
                  }
                  final members = await ref.read(
                    recoveryMembersProvider(channel).future,
                  );
                  if (!valid()) return;
                  final cache = ref.read(userCacheProvider);
                  final missing = [
                    for (final m in members)
                      if (ref
                              .read(userCacheProvider.notifier)
                              .awaitingRefresh(m.pubkey) ||
                          QueueNames.missingName(
                            m.pubkey,
                            cache[m.pubkey]?.displayName ?? m.displayName ?? '',
                          ))
                        m.pubkey,
                  ];
                  directory.missing = missing;
                  final uncertain = missing.isEmpty
                      ? <String>{}
                      : await ref
                            .read(userCacheProvider.notifier)
                            .unverifiedQueueNames(missing);
                  if (!valid()) return;
                  final profiles = ref.read(userCacheProvider);
                  final answers = await compute(_resolveEdits, (
                    edits,
                    [
                      for (final member in members)
                        if (!uncertain.contains(member.pubkey))
                          memberMentionCandidate(
                            member,
                            userCache: profiles,
                            ownerByAgentPubkey: const {},
                          ),
                    ],
                    uncertain,
                  ));
                  if (!valid()) return;
                  for (final (index, edit) in edits.indexed) {
                    resolutions[edit] = (revision, version, answers[index]);
                  }
                  retryChecks();
                } catch (_) {
                  // Retry or reconnect reopens a failed roster or profile read.
                } finally {
                  if (isCurrent() && queue.revision != revision) retryChecks();
                }
              }());
              return null;
            }

            final revision = queue.revision;
            if (await queue.readyForOrderedOutbox(keys, null, resolve)) {
              checked[message.id] = (queue, revision, checkedDirectory);
              if (!isCurrent()) return false;
              if (idle(message)) return true;
            }
            if (!disposed && waiting.add(queue)) {
              queue.releaseListeners.add(resume);
            }
            if (queue.restoreFailed && attempted.add(queue)) {
              unawaited(queue.ensureReady().catchError((Object _) {}));
            }
            return false;
          } catch (_) {
            return false;
          }
        },
        releaseDraft: (message) async {
          return ref
              .read(composeDraftsProvider.notifier)
              .releaseOutboxDraft(
                composeDraftKey(
                  message.draft.channelId,
                  threadHeadId: message.draft.parentId,
                ),
                message.id,
              );
        },
        sender: ref.read(outboxSendMessageProvider),
        prepare: (message) async {
          prepared.remove(message.id);
          await ownership.remove(message.id)?.$2;
        },
        showAccepted: (message, event) {
          final draft = message.draft;
          if (event != null) {
            ref.read(showOutboxAcceptedProvider)(
              channelId: draft.channelId,
              personal: draft.personal,
              event: event,
            );
          }
          if (draft.parentId == null &&
              defaultTargetPlatform == TargetPlatform.iOS) {
            final channel = ref
                .read(channelsProvider)
                .value
                ?.where((item) => item.id == draft.channelId)
                .firstOrNull;
            if (channel != null) {
              unawaited(
                donateShareSuggestion(
                  communityId: scope.communityId,
                  channelId: channel.id,
                  displayName: channel.displayLabel(
                    currentPubkey: scope.pubkey,
                  ),
                  recipientCount: channel.memberCount - 1,
                ),
              );
            }
          }
        },
      );
      needsRetry = await delivery.drain(scope, isCurrent, retryDeferred: false);
    } catch (error) {
      debugPrint('Message outbox unavailable: ${error.runtimeType}');
      needsRetry = true;
    } finally {
      if (isCurrent()) {
        ownership.removeWhere((id, _) => !usedOwnership.contains(id));
        prepared.retainAll(usedOwnership);
        backlog.retainAll(demand);
        directories.removeWhere((channel, directory) {
          if (usedDirectories.contains(channel)) return false;
          directory.dispose();
          return true;
        });
        if (backlog.isEmpty) {
          rotate?.cancel();
          rotate = null;
        } else if (directories.length < maxDirectories) {
          requested = true;
        } else {
          // Busy agents and unresolved edits must eventually yield a slot.
          rotate ??= Timer(const Duration(seconds: 8), () {
            rotate = null;
            if (!isCurrent()) return;
            for (final entry in directories.entries.toList()) {
              if (entry.value.roster.read().isLoading) continue;
              directories.remove(entry.key)?.dispose();
              break;
            }
            retryChecks();
          });
        }
      }
      running = false;
    }
    if (disposed) return;
    if (requested) {
      unawaited(drain());
      return;
    }
    if (needsRetry && isCurrent()) {
      retry?.cancel();
      retry = Timer(Duration(seconds: retrySeconds), () {
        requested = true;
        unawaited(drain());
      });
      retrySeconds = (retrySeconds * 2).clamp(2, 60);
    } else {
      retrySeconds = 2;
    }
  }

  void resetChecks() {
    rotate?.cancel();
    rotate = null;
    ownership.clear();
    prepared.clear();
    backlog.clear();
    receipts.dispose();
    receipts = OutboxReceipts();
    detach();
    for (final directory in directories.values) {
      directory.dispose();
    }
    directories.clear();
    checkGeneration++;
    resolutions = Expando();
    attempted.clear();
  }

  void wake() {
    retry?.cancel();
    requested = true;
    unawaited(drain());
  }

  retryChecks = wake;
  resume = () {
    if (!disposed && activity.isNotEmpty) {
      scheduleMicrotask(wake);
      return;
    }
    if (!disposed &&
        waiting.any(
          (queue) =>
              !queue.writing &&
              (!queue.restoreFailed || !attempted.contains(queue)),
        )) {
      scheduleMicrotask(wake);
    }
  };
  ref.listen(_retryOrderedText, (_, target) {
    if (target == null) return;
    final (channel, queue, id) = target;
    receipts.retry(id);
    if (queue != null) attempted.remove(queue);
    final directory = directories[channel];
    if (directory != null) {
      directory.version = Object();
      ref.read(userCacheProvider.notifier).retryMissingNames(directory.missing);
    }
    wake();
  });
  final subscription = store.changes.listen((_) => wake());
  ref.listen(authProvider.select((auth) => auth.asData?.value.status), (_, _) {
    epoch++;
    resetChecks();
    wake();
  });
  ref.listen(textOutboxScopeProvider, (previous, next) {
    if (previous != next) {
      epoch++;
      for (final timer in turns.values) {
        timer.cancel();
      }
      turns.clear();
      resetChecks();
    }
    wake();
  });
  ref.listen(relayConfigProvider.select((config) => config.baseUrl), (_, _) {
    epoch++;
    resetChecks();
    wake();
  });
  ref.listen(relaySessionProvider.select((session) => session.status), (_, _) {
    resetChecks();
    epoch++;
    wake();
  });
  ref.onDispose(() {
    disposed = true;
    rotate?.cancel();
    receipts.dispose();
    for (final directory in directories.values) {
      directory.dispose();
    }
    directories.clear();
    for (final timer in turns.values) {
      timer.cancel();
    }
    detach();
    retry?.cancel();
    unawaited(subscription.cancel());
  });
  scheduleMicrotask(() {
    if (!disposed) wake();
  });
});

/// Rechecks, just before delivery, that the viewer still owns every Solo agent
/// a queued message addresses without having typed it.
///
/// Throws [MentionTagException] when any of them is no longer the viewer's,
/// and [ActiveCommunityChangedError] when the send went stale while checking.
@visibleForTesting
Future<void> verifyImplicitSoloAgents(
  List<String> agents, {
  required Future<bool> Function(String agent) owns,
  required bool Function() isCurrent,
}) async {
  final unique = agents.toSet();
  if (unique.isEmpty) return;
  final owned = await Future.wait([for (final agent in unique) owns(agent)]);
  if (!isCurrent()) {
    throw ActiveCommunityChangedError('Queued send changed communities.');
  }
  if (owned.contains(false)) {
    throw const MentionTagException(MentionTagError.notMember);
  }
}

/// The roster a queued DM saves its partners from, as the composer's
/// preflight admits mentions: the loaded roster, kept while a refresh is in
/// flight, or the conversation metadata when the last read failed. A roster
/// cached before a failed read can predate a member who joined in place,
/// whom the preflight already admitted from the metadata.
List<ChannelMember>? _queuedDmRoster(Ref ref, String channelId) {
  final read = ref.read(channelMembersProvider(channelId));
  if (read.hasError && !read.isLoading) return null;
  return ref.read(latestChannelMembersProvider(channelId));
}
