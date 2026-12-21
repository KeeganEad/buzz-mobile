import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/auth/auth_provider.dart';
import '../../shared/community/community.dart';
import '../../shared/community/community_provider.dart';
import '../../shared/me/me_assistants.dart';
import '../../shared/drafts/compose_drafts_provider.dart';
import '../../shared/mentions/agent_identity_provider.dart';
import '../../shared/mentions/mention_tags.dart';
import '../../shared/outbox/text_outbox_store.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/relay/relay.dart';
import '../../shared/share/share_suggestions.dart';
import 'channel.dart';
import 'channel_management_provider.dart';
import 'channels_provider.dart';
import 'message_mention_pubkeys.dart';
import 'send_message_provider.dart';
import 'text_outbox_delivery.dart';

/// Whether this client has the native backup-excluded outbox directory.
final textOutboxSupportedProvider = Provider<bool>(
  (_) => Platform.isIOS || Platform.isAndroid,
);

/// The active saved membership authorized to enqueue and deliver text.
final textOutboxScopeProvider = Provider<TextOutboxScope?>((ref) {
  return _membershipScope(
    active: ref.watch(activeCommunityProvider).asData?.value,
    config: ref.watch(relayConfigProvider),
    pubkey: ref.watch(myPubkeyProvider),
    communities: () => ref.watch(communityListProvider).asData?.value,
  );
});

/// The membership the session is on: the active community, when the relay
/// config is on it and it is still saved with the same key.
TextOutboxScope? _membershipScope({
  required Community? active,
  required RelayConfig config,
  required String? pubkey,
  required List<Community>? Function() communities,
}) {
  if (active == null ||
      pubkey == null ||
      !config.isSameCommunity(
        RelayConfig(baseUrl: active.relayUrl, nsec: active.nsec),
      )) {
    return null;
  }
  if (communities()?.any(
        (item) => item.id == active.id && item.nsec == active.nsec,
      ) !=
      true) {
    return null;
  }
  return (communityId: active.id, pubkey: pubkey);
}

final _outboxChangesProvider = StreamProvider.autoDispose
    .family<int, TextOutboxScope>((ref, scope) {
      return ref.watch(textOutboxStoreProvider).changesFor(scope);
    });

/// The scope's recoverable text, updated after each durable change.
final textOutboxMessagesProvider = FutureProvider.autoDispose
    .family<List<TextOutboxMessage>, TextOutboxScope>((ref, scope) {
      ref.watch(_outboxChangesProvider(scope));
      return ref.read(textOutboxStoreProvider).list(scope);
    });

/// A saved community's signer, read without deriving a key: the pubkey saved
/// with it, or, for an older one saved without, the session's own cached
/// pubkey when it is the community the session signs in to. Any other
/// membership saved without a pubkey has no cached signer to read.
String? _signerOf(ProviderContainer container, Community community) {
  final saved = community.pubkey?.toLowerCase();
  if (saved != null && saved.isNotEmpty) return saved;
  final nsec = community.nsec;
  if (nsec == null || nsec != container.read(relayConfigProvider).nsec) {
    return null;
  }
  return container.read(myPubkeyProvider)?.toLowerCase();
}

/// The scope a send is made under: the one shown, or, while a reload in place
/// leaves none, the active community the session is on, with its signer.
/// There is none while the session is on another relay, so nothing binds a
/// send to a community it isn't sent to.
TextOutboxScope? outboxScopeForSubmit(ProviderContainer container) {
  final shown = container.read(textOutboxScopeProvider);
  if (shown != null) return shown;
  // The session's cached pubkey, which belongs to the active community once
  // the config check passes.
  return _membershipScope(
    active: container.read(activeCommunityProvider).value,
    config: container.read(relayConfigProvider),
    pubkey: container.read(myPubkeyProvider),
    communities: () => container.read(communityListProvider).value,
  );
}

/// The saved community [scope] belongs to, if it and its signer are still on
/// this device. A removal or sign-out is deliberate and leaves nothing, so
/// a scope that no longer names one has no row to wait in.
Community? savedCommunityForScope(
  ProviderContainer container,
  TextOutboxScope scope,
) {
  final communities = container.read(communityListProvider).value;
  for (final community in communities ?? const <Community>[]) {
    if (community.id != scope.communityId || community.accountSyncRemoved) {
      continue;
    }
    if (_signerOf(container, community) == scope.pubkey.toLowerCase()) {
      return community;
    }
  }
  return null;
}

/// Enqueues the settled composer payload and checks that it still belongs to
/// the active community. A local write failure propagates to the composer.
/// A [failed] row is decided from the saved memberships, with no wait: while
/// that community and signer are still saved, it is written under the scope it
/// was sent under, even when another community or account is shown (or none,
/// during a reload in place), and waits there until the person returns.
/// Otherwise it is dropped.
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
        String? implicitSoloAgent,
        NostrEvent? possiblySent,
        bool failed = false,
        List<String>? sentDmPartners,
      }) async {
        if (scope == null ||
            ref.read(textOutboxScopeProvider) != scope &&
                !(failed &&
                    savedCommunityForScope(ref.container, scope) != null)) {
          throw ActiveCommunityChangedError('Queued send changed communities.');
        }
        // A possibly delivered event is republished as signed, so its row
        // keeps the recipients it was signed with. Any other DM row keeps
        // its partners and typed mentions, and this build decides its tags
        // when it's signed, from the same rule as a live send.
        // A refused send carries the partners its own send resolved, so the
        // row can't be narrower than what the message was addressed with, and
        // nothing is looked up again.
        final dmPartners = possiblySent == null && channel?.isDm == true
            ? [
                for (final partner
                    in sentDmPartners ??
                        dmParticipantPubkeys(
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
                  implicitSoloAgent: implicitSoloAgent,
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
                possiblySent: possiblySent,
                failed: failed,
              );
        } catch (error) {
          debugPrint('Could not commit a queued send: ${error.runtimeType}');
          throw StateError(
            'Couldn’t save this message on your device. Try again.',
          );
        }
        // A removal that landed during the write leaves nothing on disk.
        if (failed && savedCommunityForScope(ref.container, scope) == null) {
          await ref
              .read(textOutboxStoreProvider)
              .discard(scope, id)
              .then((_) {}, onError: (Object _) {});
          throw ActiveCommunityChangedError('Queued send changed communities.');
        }
      },
);

/// Runs the outbox across conversations while the signed-in app is active.
final textOutboxRunnerProvider = Provider<void>((ref) {
  final store = ref.watch(textOutboxStoreProvider);
  var epoch = 0;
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
    running = true;
    var needsRetry = false;
    try {
      final delivery = TextOutboxDelivery(
        store: store,
        releaseDraft: (message) => ref
            .read(composeDraftsProvider.notifier)
            .releaseOutboxDraft(
              composeDraftKey(
                message.draft.channelId,
                threadHeadId: message.draft.parentId,
              ),
              message.id,
            ),
        sender: ref.read(outboxSendMessageProvider),
        prepare: (message) async {
          if (message.draft.implicitSoloAgent case final agent?) {
            ref.invalidate(meAssistantOwnershipProvider(agent));
            final owned = await ref.read(
              meAssistantOwnershipProvider(agent).future,
            );
            if (!isCurrent()) {
              throw ActiveCommunityChangedError(
                'Queued send changed communities.',
              );
            }
            if (!owned) {
              throw const MentionTagException(MentionTagError.notMember);
            }
          }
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
      needsRetry = await delivery.drain(scope, isCurrent);
    } catch (error) {
      debugPrint('Message outbox unavailable: ${error.runtimeType}');
      needsRetry = true;
    } finally {
      running = false;
    }
    if (disposed) return;
    if (needsRetry && isCurrent()) {
      retry?.cancel();
      retry = Timer(Duration(seconds: retrySeconds), () {
        requested = true;
        unawaited(drain());
      });
      retrySeconds = (retrySeconds * 2).clamp(2, 60);
    } else {
      retrySeconds = 2;
      if (requested) unawaited(drain());
    }
  }

  void wake() {
    retry?.cancel();
    requested = true;
    unawaited(drain());
  }

  final subscription = store.deliverableChanges.listen((_) => wake());
  ref.listen(authProvider.select((auth) => auth.asData?.value.status), (_, _) {
    epoch++;
    wake();
  });
  ref.listen(textOutboxScopeProvider, (previous, next) {
    if (previous != next) epoch++;
    wake();
  });
  ref.listen(relaySessionProvider.select((session) => session.status), (_, _) {
    epoch++;
    wake();
  });
  ref.onDispose(() {
    disposed = true;
    retry?.cancel();
    unawaited(subscription.cancel());
  });
  scheduleMicrotask(() {
    if (!disposed) wake();
  });
});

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
