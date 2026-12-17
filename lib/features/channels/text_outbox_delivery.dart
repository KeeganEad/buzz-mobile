import 'package:flutter/foundation.dart';

import '../../shared/mentions/mention_tags.dart';
import '../../shared/outbox/text_outbox_store.dart';
import '../../shared/relay/relay.dart';
import 'queued_event_journal.dart';
import 'send_message_provider.dart';

class _BusyRecipient implements Exception {
  const _BusyRecipient();
}

/// Delivers a scope's queued messages in order through the normal sender.
///
/// Each send runs inside a [QueuedEventJournal], so the sender saves a new
/// signature before it can reach the socket and republishes a saved one
/// unchanged. A saved event the relay can no longer take and a strong read
/// misses waits for the user: it may have been delivered and then deleted.
final class TextOutboxDelivery {
  TextOutboxDelivery({
    required this.store,
    required this.releaseDraft,
    required this.sender,
    this.prepare,
    this.soloReady,
    this.idle,
    required this.showAccepted,
  });

  final TextOutboxStore store;
  final Future<bool> Function(TextOutboxMessage) releaseDraft;
  final SendMessage sender;
  final bool Function(TextOutboxMessage)? idle;
  final Future<bool> Function(TextOutboxMessage)? soloReady;

  /// Checks a row that has never been signed before its first signature.
  final Future<void> Function(TextOutboxMessage)? prepare;

  /// Reports the accepted event, or null when it was never signed here.
  final void Function(TextOutboxMessage, NostrEvent?) showAccepted;

  /// Delivers pending messages in commit order. Returns true when a temporary
  /// failure needs a scheduled retry.
  Future<bool> drain(
    TextOutboxScope scope,
    bool Function() isCurrent, {
    bool retryDeferred = true,
  }) async {
    // Startup first removes sends for memberships no longer saved.
    await store.reconciled;
    final retirement = store.retirement;
    final current = isCurrent;
    isCurrent = () => current() && retirement == store.retirement;
    final deferred = <String, Set<String>>{};
    for (final message in await store.list(scope)) {
      if (!isCurrent()) return false;
      if (message.status != TextOutboxStatus.pending) continue;
      // If Solo was unavailable at enqueue, preserve order in that chat
      // without stopping delivery to independent conversations.
      final channel = message.draft.channelId;
      final earlier = deferred[channel];
      final keys = {
        ...message.draft.recipients,
        ...message.draft.implicitSoloAgents,
      };
      if (earlier != null &&
          (earlier.isEmpty || keys.isEmpty || keys.any(earlier.contains))) {
        if (earlier.isNotEmpty) earlier.addAll(keys);
        continue;
      }
      if (message.ordered) {
        final event = message.signedEvent;
        if (event != null) {
          bool accepted;
          try {
            accepted = await sender.wasAccepted(event);
          } catch (_) {
            // A failed read, like a miss, cannot authorize fresh signing.
            accepted = false;
          }
          if (!isCurrent()) return false;
          if (accepted) {
            if (!await releaseDraft(message)) return true;
            if (!isCurrent()) return false;
            showAccepted(message, event);
            await store.remove(scope, message.id);
            continue;
          }
        }
        if (!await (soloReady?.call(message) ?? Future.value(false))) {
          (deferred[channel] ??= {}).addAll(keys);
          continue;
        }
        if (!isCurrent()) return false;
      }
      final retry = await _send(scope, message, isCurrent);
      if (retry == null) {
        (deferred[channel] ??= {}).addAll(keys);
        continue;
      }
      if (retry) return true;
    }
    return retryDeferred && deferred.isNotEmpty;
  }

  Future<bool?> _send(
    TextOutboxScope scope,
    TextOutboxMessage message,
    bool Function() isCurrent,
  ) async {
    void validateScope() {
      if (!isCurrent() || store.isRetiring(scope.communityId)) {
        throw ActiveCommunityChangedError('Queued send changed communities.');
      }
    }

    bool busy() => message.ordered && !(idle?.call(message) ?? true);
    var signed = message.signedEvent;
    var allowedPublish = false;
    final journal = QueuedEventJournal(signed, (event) async {
      validateScope();
      if (event.pubkey != scope.pubkey) {
        throw ActiveCommunityChangedError('Queued send changed signers.');
      }
      await store.saveSignature(scope, message.id, event);
      signed = event;
    });
    try {
      if (!await releaseDraft(message)) return true;
      validateScope();
      await journal.run(() async {
        if (message.signedEvent == null) await prepare?.call(message);
        validateScope();
        if (busy()) throw const _BusyRecipient();
        final draft = message.draft;
        final saved = message.signedEvent;
        // An unsigned DM row decides its tags now, before its first
        // signature, from its typed mentions, its saved partners and the
        // live send's rule. A saved one is republished exactly as signed:
        // its own tags are the recipients, and passing no partners keeps the
        // sender from deciding them again.
        // The saved mentions include a 1:1 partner known to be an agent when
        // queued. The saved recipients, which a rollback sends, aren't read
        // here: a fallback tag in them is decided again at signing.
        final recipients = saved == null
            ? draft.mentions ?? draft.recipients
            : readMentionTags(saved.tags).mentions;
        await sender.call(
          channelId: draft.channelId,
          dmPartners: saved == null ? draft.dmPartners : null,
          content: draft.content,
          mentionPubkeys: recipients,
          parentEventId: draft.parentId,
          rootEventId: draft.rootId,
          mediaTags: [
            ...draft.tags,
            // The row id keeps two sends of the same text signed in the same
            // second apart. A saved event is republished as signed, so it
            // needs no stamp tags here.
            if (saved == null) ['client-id', message.id],
          ],
          validateDelivery: validateScope,
          // Sign-out can begin while the publish waits on the relay's rate
          // limit, so the fence is checked again right before the socket.
          mayPublish: () async {
            if (!isCurrent() || store.isRetiring(scope.communityId)) {
              return false;
            }
            if ((message.ordered &&
                    !await (soloReady?.call(message) ?? Future.value(false))) ||
                busy()) {
              throw const _BusyRecipient();
            }
            validateScope();
            allowedPublish = true;
            return true;
          },
        );
      });
      validateScope();
      showAccepted(message, signed);
      await store.remove(scope, message.id);
      return false;
    } on _BusyRecipient {
      if (message.signedEvent == null &&
          signed != null &&
          !allowedPublish &&
          isCurrent()) {
        try {
          try {
            await store.clearUnpublishedSignature(scope, message);
          } catch (_) {
            // Retry a transient write before relinquishing proof that these
            // bytes never crossed the publish fence.
            await store.clearUnpublishedSignature(scope, message);
          }
        } catch (_) {
          return true;
        }
      }
      return null;
    } on ActiveCommunityChangedError {
      if (isCurrent() && busy()) return null;
      return false;
    } on QueuedDeliveryUnconfirmed {
      // Those bytes can't be delivered now, and the relay may have deleted
      // them, so the user decides whether to send the text again.
      if (!isCurrent()) return false;
      await store.markUnconfirmed(scope, message.id);
      return false;
    } on RelayEventRejectedException catch (error) {
      if (!isCurrent()) return false;
      final transient = switch (error.reason) {
        RelayReason.rateLimited || RelayReason.error => true,
        _ => false,
      };
      if (!transient) {
        await store.setStatus(scope, message.id, TextOutboxStatus.failed);
      }
      return transient;
    } on MentionTagException {
      // Unsigned text whose recipients can't be addressed waits for Retry
      // rather than blocking every send behind it.
      if (!isCurrent()) return false;
      await store.setStatus(scope, message.id, TextOutboxStatus.failed);
      return false;
    } on Exception catch (error) {
      debugPrint('Queued send will retry: ${error.runtimeType}');
      return isCurrent();
    } catch (error) {
      debugPrint('Queued send will retry: ${error.runtimeType}');
      return isCurrent();
    }
  }
}
