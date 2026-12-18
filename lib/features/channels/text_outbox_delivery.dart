import 'dart:async';

import 'package:flutter/foundation.dart';

import '../../shared/mentions/mention_tags.dart';
import '../../shared/outbox/text_outbox_store.dart';
import '../../shared/relay/relay.dart';
import 'queued_event_journal.dart';
import 'send_message_provider.dart';

class _BusyRecipient implements Exception {
  const _BusyRecipient();
}

/// Shared by successive drains of one active account. Never keep the drain
/// waiting on HTTP when a new socket send or a cancellation arrives.
final class OutboxReceipts {
  OutboxReceipts({Timer Function(Duration, VoidCallback)? schedule})
    : _schedule = schedule ?? Timer.new;
  final Timer Function(Duration, VoidCallback) _schedule;

  final _pending = <String, Future<void>>{};
  final _answers = <String, bool>{};

  final _failed = <String, String>{};
  final _timers = <String, Timer>{};
  final _seconds = <String, int>{};
  bool _disposed = false;

  bool _preferRetry = false;
  Set<String> _pendingRows = {};
  int _failures = 0;
  int _pauseSeconds = 2;
  final _manual = <String>{};
  final _attempted = <String>{};

  void _accepted() {
    _preferRetry = false;
    _failures = 0;
    _pauseSeconds = 2;
    _attempted.clear();
    _cooldown?.cancel();
    _cooldown = null;
  }

  Timer? _cooldown;

  void retry(String row) {
    _manual.add(row);
    _timers.remove(row)?.cancel();
    _failed.removeWhere((id, failedRow) {
      if (row != failedRow) return false;
      _answers.remove(id);
      return true;
    });
  }

  bool waiting(String id) => _timers.containsKey(id);

  void defer(String id, VoidCallback wake) {
    if (_disposed || waiting(id)) return;
    final seconds = _seconds[id] ?? 2;
    _seconds[id] = (seconds * 2).clamp(2, 60);
    _timers[id] = _schedule(Duration(seconds: seconds), () {
      _timers.remove(id);
      if (_cooldown == null) wake();
    });
  }

  void dispose() {
    _disposed = true;
    _cooldown?.cancel();
    for (final timer in _timers.values) {
      timer.cancel();
    }
  }

  void retainRows(Set<String> rows) {
    _pendingRows = rows;
    _manual.retainAll(rows);
    _attempted.retainAll(rows);
    _seconds.removeWhere((id, _) {
      if (rows.contains(id)) return false;
      _timers.remove(id)?.cancel();
      return true;
    });
  }

  void retain(Set<String> ids) {
    _failed.removeWhere((id, _) => !ids.contains(id));
    _answers.removeWhere((id, _) => !ids.contains(id));
  }

  bool? check(
    String row,
    NostrEvent event,
    SendMessage sender,
    VoidCallback? wake,
  ) {
    final id = event.id;
    if (_answers.containsKey(id)) return _answers[id];
    if (_pending.length < 4) {
      _pending.putIfAbsent(id, () async {
        try {
          _answers[id] = await sender.wasAccepted(event);
        } catch (_) {
          // A failed read, like a miss, cannot authorize fresh signing.
          _failed[id] = row;
          _answers[id] = false;
        } finally {
          _pending.remove(id);
          wake?.call();
        }
      });
    }
    return null;
  }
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
    this.membersReady,
    this.retainDirectory,
    this.receipts,
    this.wake,
    required this.showAccepted,
  });

  final bool Function()? Function(TextOutboxMessage)? membersReady;
  final void Function(String channel)? retainDirectory;
  final OutboxReceipts? receipts;
  final VoidCallback? wake;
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
    final stopped = store.beginPass();
    try {
      return await _deliver(scope, isCurrent, stopped, retryDeferred);
    } finally {
      store.endPass(stopped);
    }
  }

  // If activity starts during the final SQLite commit and storage then
  // fails, retain the original draft until the clear succeeds. Only the
  // exact event refused by this process can use this path.
  static final _withheld = Expando<Map<String, TextOutboxMessage>>();

  Set<String> _keys(TextOutboxMessage row) => {
    if (row.ordered || row.draft.personal) ...[
      ...row.draft.recipients,
      ...row.draft.implicitSoloAgents,
    ],
  };

  Future<bool> _deliver(
    TextOutboxScope scope,
    bool Function() active,
    Set<(TextOutboxScope, String)> stopped,
    bool retryDeferred,
  ) async {
    final checks = receipts ?? OutboxReceipts();
    while (active()) {
      final rows = await store.list(scope);
      for (final row in rows) {
        if (row.status != TextOutboxStatus.pending) continue;
        // Keep existing roster listeners across pauses without starting
        // new requests for rows that aren't eligible to send yet.
        if (row.ordered || row.draft.personal) {
          retainDirectory?.call(row.draft.channelId);
        }
        if (store.takeRetry(scope, row.id)) {
          checks.retry(row.id);
        }
      }
      final withheld = _withheld[store] ??= {};
      var retryClear = false;
      checks.retainRows({
        for (final row in rows)
          if (row.status == TextOutboxStatus.pending) row.id,
      });
      checks.retain({
        for (final row in rows)
          if (row.signedEvent case final event?) event.id,
      });
      final deferred = <String, Set<String>>{};
      var awaitingReceipt = false;
      void hold(String channel, Set<String> keys) {
        final previous = deferred[channel];
        if (previous == null) {
          deferred[channel] = keys;
        } else if (keys.isEmpty) {
          previous.clear();
        } else if (previous.isNotEmpty) {
          previous.addAll(keys);
        }
      }

      // Rotate only the first pending send for each independent audience.
      // Later overlapping rows stay in arrival order behind those heads.
      final tried = checks._attempted;
      final fresh = <TextOutboxMessage>[];
      final retrying = <String, TextOutboxMessage>{};
      final later = <TextOutboxMessage>[];
      if (tried.isNotEmpty) {
        for (final row in rows) {
          if (row.status != TextOutboxStatus.pending) continue;
          final channel = row.draft.channelId;
          final earlier = deferred[channel];
          final keys = _keys(row);
          if (earlier != null &&
              (earlier.isEmpty || keys.isEmpty || keys.any(earlier.contains))) {
            later.add(row);
          } else if (tried.contains(row.id)) {
            retrying[row.id] = row;
          } else {
            fresh.add(row);
          }
          hold(channel, keys);
        }
        deferred.clear();
      }
      final scheduled = tried.isEmpty
          ? rows
          : [
              if (!checks._preferRetry) ...fresh,
              for (final id in tried) ?retrying[id],
              if (checks._preferRetry) ...fresh,
              ...later,
            ];
      for (final message in scheduled) {
        if (!active()) return false;
        bool isCurrent() => active() && !stopped.contains((scope, message.id));
        if (message.status != TextOutboxStatus.pending) continue;
        // If Solo was unavailable at enqueue, preserve order in that chat
        // without stopping delivery to independent conversations.
        final channel = message.draft.channelId;
        final earlier = deferred[channel];
        final keys = _keys(message);
        final event = message.signedEvent;
        if (!isCurrent() || checks.waiting(message.id)) {
          hold(channel, keys);
          continue;
        }
        if (earlier != null &&
            (earlier.isEmpty || keys.isEmpty || keys.any(earlier.contains))) {
          hold(channel, keys);
          continue;
        }
        if (message.ordered) {
          if (event != null) {
            final original = withheld[event.id];
            if (original != null && original.id == message.id) {
              try {
                await store.clearUnpublishedSignature(scope, original);
                withheld.remove(event.id);
              } catch (_) {
                // Keep unrelated sends moving even during storage failure.
              }
              retryClear = true;
              hold(channel, keys);
              continue;
            }
            final accepted = checks.check(message.id, event, sender, wake);
            if (accepted == null) {
              awaitingReceipt = true;
              hold(channel, keys);
              continue;
            }
            if (accepted) {
              if (!await releaseDraft(message)) return true;
              if (!isCurrent()) continue;
              showAccepted(message, event);
              await store.remove(scope, message.id);
              continue;
            }
          }
          if (!await (soloReady?.call(message) ?? Future.value(false))) {
            hold(channel, keys);
            continue;
          }
          if (!isCurrent()) {
            hold(channel, keys);
            continue;
          }
        }
        // Still reconcile receipts during an outage. Only publishing pauses.
        if (checks._cooldown != null && !checks._manual.contains(message.id)) {
          hold(channel, keys);
          continue;
        }
        final currentRoster = membersReady?.call(message);
        if (membersReady != null && currentRoster == null) {
          hold(channel, keys);
          continue;
        }
        var publishing = false;
        final retry = await _send(
          scope,
          message,
          isCurrent,
          () {
            publishing = true;
            checks._manual.remove(message.id);
            if (event != null) {
              checks._answers.remove(event.id);
              checks._failed.remove(event.id);
            }
          },
          checks._accepted,
          currentRoster,
        );
        if (!isCurrent() || retry == null) {
          hold(channel, keys);
          continue;
        }
        if (retry) {
          if (wake == null || receipts == null) return true;
          checks.defer(message.id, wake!);
          if (!publishing) {
            hold(channel, keys);
            continue;
          }
          // One unhealthy chat must not stall the next. Two consecutive
          // failures pause the socket across runner wakes and chat changes.
          if (checks._failures > 0 && checks._cooldown == null) {
            checks._preferRetry =
                retrying.isNotEmpty && !tried.contains(message.id);
          }
          tried
            ..remove(message.id)
            ..add(message.id);
          if (++checks._failures >= 2 &&
              !checks._disposed &&
              checks._cooldown == null) {
            final delay = checks._pauseSeconds;
            checks._pauseSeconds = (delay * 2).clamp(2, 60);
            checks._cooldown = checks._schedule(Duration(seconds: delay), () {
              checks._cooldown = null;
              // Probe once after each pause until a publish succeeds.
              checks._failures = 1;
              if (checks._pendingRows.any((id) => !checks.waiting(id))) wake!();
            });
          }
          hold(channel, keys);
        }
      }
      // Standalone callers await reconciliation. The app runner is woken
      // by completion and remains available for newly enqueued messages.
      if (wake != null || !awaitingReceipt) {
        return retryClear || (retryDeferred && deferred.isNotEmpty);
      }
      if (checks._pending.isNotEmpty) await Future.any(checks._pending.values);
    }
    return false;
  }

  Future<bool?> _send(
    TextOutboxScope scope,
    TextOutboxMessage message,
    bool Function() isCurrent,
    VoidCallback publishing,
    VoidCallback accepted,
    bool Function()? currentRoster,
  ) async {
    void validateScope() {
      if (!isCurrent() || store.isRetiring(scope.communityId)) {
        throw ActiveCommunityChangedError('Queued send changed communities.');
      }
    }

    bool busy() =>
        !(currentRoster?.call() ?? true) ||
        (message.ordered && !(idle?.call(message) ?? true));
    var signed = message.signedEvent;
    var allowedPublish = false;
    var persisted = false;
    final journal = QueuedEventJournal(signed, (event) async {
      validateScope();
      if (event.pubkey != scope.pubkey) {
        throw ActiveCommunityChangedError('Queued send changed signers.');
      }
      // Ordered sends can wait for rate limits or recipient changes. Leave
      // their durable draft unsigned until the first publish is authorized.
      if (!message.ordered) await store.saveSignature(scope, message.id, event);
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
            if (message.ordered &&
                message.signedEvent == null &&
                !allowedPublish) {
              await store.saveSignature(scope, message.id, signed!);
              persisted = true;
              // A disconnect or cancellation can win during the commit.
              // Remember this exact event before either fence can throw.
              (_withheld[store] ??= {})[signed!.id] = message;
              validateScope();
              if (busy()) throw const _BusyRecipient();
              _withheld[store]?.remove(signed!.id);
            }
            publishing();
            allowedPublish = true;
            return true;
          },
        );
      });
      validateScope();
      accepted();
      showAccepted(message, signed);
      await store.remove(scope, message.id);
      return false;
    } on RelayPublishCancelled {
      if (persisted) {
        (_withheld[store] ??= {})[signed!.id] = message;
      }
      return isCurrent();
    } on _BusyRecipient {
      if (message.signedEvent == null &&
          persisted &&
          !allowedPublish &&
          isCurrent()) {
        final id = signed!.id;
        final withheld = _withheld[store] ??= {};
        withheld[id] = message;
        try {
          await store.clearUnpublishedSignature(scope, message);
          withheld.remove(id);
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
