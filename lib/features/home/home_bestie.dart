import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../shared/agents/is_quiet_agent_message.dart';
import '../../shared/crypto/event_signing.dart';
import '../../shared/community/community_provider.dart';
import '../../shared/me/default_agent.dart';
import '../../shared/me/me_sync.dart';
import '../../shared/relay/relay.dart';
import '../channels/channel.dart';
import '../channels/channel_management_provider.dart';
import '../channels/channels_provider.dart';
import '../channels/send_message_provider.dart';
import 'home_bestie_visual.dart';
import 'home_phone_turn.dart';

final homeBestieProvider = Provider(HomeBestie.new);

/// Sends one Home turn through the normal Bestie DM and waits for its answer.
class HomeBestie {
  HomeBestie(this._ref);

  final Ref _ref;

  Future<HomeBestieReply?> ask({
    required String recipient,
    required String question,
    required int viewportWidth,
    required Channel? cachedChannel,
    String screen = 'home',
    String? selectedChannel,
    HomePhoneOpen? openOnPhone,
    required HomePhoneRead readOnPhone,
    required Future<void> cancelled,
    required bool Function() isCurrent,
    required ValueChanged<String> onStandaloneMessage,
  }) async {
    final scope = _ref.read(meSyncProvider);
    bool current() =>
        _ref.mounted &&
        isCurrent() &&
        _ref.read(meSyncProvider) == scope &&
        _ref.read(defaultAgentProvider).asData?.value == recipient;

    if (!current()) return null;
    final channel =
        cachedChannel ??
        await _ref.read(channelActionsProvider).openDm(pubkeys: [recipient]);
    if (!current()) return null;
    if (!channel.isDm) {
      throw StateError('The Bestie conversation is unavailable.');
    }

    final answer = Completer<HomeBestieReply?>();
    final closed = Completer<void>();
    final relay = _ref.read(relaySessionProvider.notifier);
    final viewer = _ref.read(myPubkeyProvider);
    final observeViewer = isActiveDirectConversation(
      channel,
      _ref.read(channelsProvider.notifier).cachedMembersForChannel(channel.id),
      viewer,
      recipient,
    );
    final since = clock.now().millisecondsSinceEpoch ~/ 1000;
    NostrEvent? request;
    var sawPublishedRequest = false;
    var canReadNextDm = observeViewer;
    String? acceptedReply;
    var latestStandaloneAt = 0;
    final communityId = _ref.read(activeCommunityProvider).asData?.value?.id;
    Future<void> registerNotification(
      String id,
      bool register, {
      String? replyId,
    }) async {
      if (defaultTargetPlatform != TargetPlatform.iOS) return;
      try {
        await const MethodChannel(
          'buzz/push',
        ).invokeMethod<void>('homeVoiceNotification', {
          'eventId': id,
          'channelId': channel.id,
          'communityId': communityId,
          'observeDirect': observeViewer,
          'replyId': replyId,
          'bestiePubkey': recipient,
          'register': register,
        });
      } on PlatformException {
        // A push setup failure must not interrupt conversation.
      } on MissingPluginException {
        // The foreground relay reply still works without native push.
      }
    }

    void accept(NostrEvent event, {bool live = true}) {
      final sent = request;
      final fromViewer = observeViewer && event.pubkey == viewer;
      if (sent == null ||
          !current() ||
          answer.isCompleted ||
          event.kind != EventKind.streamMessage ||
          (event.pubkey != recipient && !fromViewer) ||
          event.channelId != channel.id ||
          isQuietAgentMessage(event.tags)) {
        return;
      }
      final isReply = event.parentEventId == sent.id;
      if (!fromViewer &&
          !isReply &&
          (event.parentEventId != null ||
              event.createdAt < sent.createdAt ||
              event.createdAt < latestStandaloneAt)) {
        return;
      }
      try {
        verifiedNostrEventFromJson(jsonEncode(event.toJson()));
      } catch (_) {
        return;
      }
      if (fromViewer) {
        if (event.id == sent.id) {
          sawPublishedRequest = true;
        } else {
          // Another client can write to the same DM while Home is listening.
          canReadNextDm = false;
        }
        return;
      }
      final reply = event.content.trim();
      if (reply.isEmpty) return;
      final message = HomeBestieReply(reply, event.tags);
      // Some Bestie runtimes post a directed DM without a reply reference.
      // Read it only in an uninterrupted live turn in this one-to-one DM.
      final directedLiveDm =
          live &&
          sawPublishedRequest &&
          canReadNextDm &&
          event.tags.any(
            (tag) => tag.length >= 2 && tag[0] == 'p' && tag[1] == viewer,
          );
      if (isReply || directedLiveDm) {
        acceptedReply = event.id;
        unawaited(registerNotification(sent.id, true, replyId: event.id));
        answer.complete(message);
      } else {
        latestStandaloneAt = event.createdAt;
        onStandaloneMessage(message.display);
      }
    }

    final config = _ref.read(relayConfigProvider);
    final phone = openOnPhone == null || viewer == null || config.nsec == null
        ? null
        : HomePhoneTurn(
            relay: relay,
            nsec: config.nsec!,
            owner: viewer,
            bestie: recipient,
            channel: channel.id,
            turn: () => request?.id,
            active: () => current() && !answer.isCompleted,
            open: openOnPhone,
            read: readOnPhone,
          );
    void Function()? stopPhone;
    void Function()? unsubscribe;
    void stopWatching() {
      stopPhone?.call();
      stopPhone = null;
      unsubscribe?.call();
      unsubscribe = null;
    }

    unawaited(
      cancelled.then((_) {
        stopWatching();
        if (!answer.isCompleted) answer.complete(null);
      }),
    );

    try {
      try {
        stopPhone = await phone?.subscribe();
      } catch (_) {
        // The ordinary conversation still works on a relay without observer frames.
      }
      if (!current()) return null;
      unsubscribe = await relay.subscribeWithStatus(
        NostrFilter(
          kinds: const [EventKind.streamMessage],
          authors: [recipient, if (observeViewer) viewer!],
          tags: {
            '#h': [channel.id],
          },
          limit: 0,
        ),
        accept,
        onStatusChanged: (status) {
          if (status == RelaySubscriptionStatus.retrying) canReadNextDm = false;
        },
        resumeSince: false,
        onClosed: (_) {
          if (!closed.isCompleted) closed.complete();
        },
      );
      if (!current()) return null;
      if (closed.isCompleted) {
        throw StateError('Couldn’t listen for a Bestie reply.');
      }
      final now = clock.now().toLocal();
      final start = DateTime(now.year, now.month, now.day);
      final end = DateTime(now.year, now.month, now.day + 1);
      await _ref
          .read(sendMessageProvider)
          .call(
            channelId: channel.id,
            channel: channel,
            content: question,
            mentionPubkeys: [recipient],
            mediaTags: [
              ['client-request', const Uuid().v4()],
              if (stopPhone != null) ['buzz-phone', '2'],
              [
                'buzz-surface',
                'mobile-voice',
                viewportWidth.clamp(240, 2048).toString(),
                if (stopPhone != null) ...[
                  screen,
                  (start.millisecondsSinceEpoch ~/ 1000).toString(),
                  (end.millisecondsSinceEpoch ~/ 1000).toString(),
                  ?selectedChannel,
                ],
              ],
            ],
            beforePublish: (event) async {
              request = event;
              await registerNotification(event.id, true);
            },
            mayPublish: () async => current(),
          );
      if (!current()) return null;
      sawPublishedRequest = true;
      final live =
          await Future.any<HomeBestieReply?>([
            answer.future,
            closed.future.then((_) => null),
          ]).timeout(
            Duration(seconds: stopPhone == null ? 35 : 90),
            onTimeout: () => null,
          );
      if (live != null || !current()) return live;

      // A reconnect can miss a live reply. Read the same signed conversation
      // once, using the signed reply reference. The user's message is never sent twice.
      if (!answer.isCompleted) {
        final recent = await relay.fetchHistory(
          NostrFilter(
            kinds: const [EventKind.streamMessage],
            authors: [recipient],
            tags: {
              '#h': [channel.id],
            },
            since: since - 30,
            limit: 20,
          ),
        );
        for (final event in recent) {
          accept(event, live: false);
        }
      }
      return answer.isCompleted ? await answer.future : null;
    } finally {
      stopWatching();
      if (acceptedReply == null) {
        if (request?.id case final id?) {
          unawaited(registerNotification(id, false));
        }
      }
    }
  }
}
