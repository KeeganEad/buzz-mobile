part of 'relay_session.dart';

class _HistorySubscription {
  final List<NostrEvent> events = [];
  final Completer<List<NostrEvent>> completer;
  final Timer timeout;
  final DateTime startedAt;

  /// Where the call was made, before any wait. Errors completed later, from a
  /// timer or a socket callback, carry it, so an escaped error's stack reaches
  /// the caller.
  final StackTrace callSite;

  void fail(Object error) => completer.completeErrorAt(error, callSite);

  void timedOut(Duration timeout) => fail(
    RelayTimeoutException(
      RelayCall.history,
      'Relay history request timed out after $timeout',
      timeout,
    ),
  );

  /// The filter of a request held until the socket authenticates.
  NostrFilter? heldFilter;

  _HistorySubscription({
    required this.completer,
    required this.timeout,
    required this.startedAt,
    required this.callSite,
  });
}

class _LiveSubscription {
  final NostrFilter filter;
  final void Function(NostrEvent) onEvent;
  final void Function(String message)? onClosed;
  final void Function(RelaySubscriptionStatus status)? onStatusChanged;

  /// Whether a replay narrows [filter] with a `since` from what this
  /// subscription last saw.
  final bool resumeSince;

  /// Where the call was made. Errors completed later, from a timer or a
  /// socket callback, carry it, so an escaped error's stack reaches the caller.
  final StackTrace callSite = StackTrace.current;

  Completer<void>? readyCompleter;
  int? lastSeenCreatedAt;

  /// Whether EOSE arrived on the current connection and no CLOSED has
  /// interrupted the stream since.
  bool liveOnConnection = false;

  /// Client clock (seconds) when the last connection this subscription was
  /// live on closed. Kept across later connections that never reach EOSE.
  int? liveUntil;

  /// The connection generation of this subscription's latest REQ, and the
  /// one on which it sent a second REQ, leaving its EOSE ambiguous.
  int? reqGeneration;
  int? ambiguousGeneration;
  int closedRetryAttempt = 0;
  Timer? closedRetryTimer;

  _LiveSubscription({
    required this.filter,
    required this.onEvent,
    this.onClosed,
    this.onStatusChanged,
    this.resumeSince = true,
    this.readyCompleter,
  });

  /// The REQ filter for a replay, resumed from what this subscription saw.
  NostrFilter get replayFilter => resumeSince
      ? filter.resumedFrom(
          lastSeenCreatedAt: lastSeenCreatedAt,
          liveUntil: liveUntil,
        )
      : filter;
}

class _ClosedRetry {
  final _LiveSubscription subscription;
  final int generation;
  _ClosedRetry({required this.subscription, required this.generation});
}

class _PendingEvent {
  final Completer<NostrEvent> completer;
  final Timer timeout;
  final DateTime startedAt;

  /// Where the call was made, before any wait. Errors completed later, from a
  /// timer or a socket callback, carry it, so an escaped error's stack reaches
  /// the caller.
  final StackTrace callSite;

  void fail(Object error) => completer.completeErrorAt(error, callSite);

  void timedOut(String eventId, Duration timeout) => fail(
    RelayAckTimeoutError(
      'Event $eventId not acknowledged within $timeout',
      timeout,
    ),
  );

  _PendingEvent({
    required this.completer,
    required this.timeout,
    required this.startedAt,
    required this.callSite,
  });
}

class _BufferedEvent {
  final String subId;
  final NostrEvent event;

  _BufferedEvent(this.subId, this.event);
}

extension on RelaySessionNotifier {
  static const _replayBatchSize = 8;
  static const _replayInterBatchDelay = Duration(milliseconds: 50);

  /// Replay all live subscriptions after a reconnect, with a time skew to
  /// catch events that occurred during the disconnect.
  Future<void> _replayLiveSubscriptions(int generation) async {
    if (_rateLimitGate.isActive) await _rateLimitGate.wait();
    if (!_isActiveConnection(generation)) return;
    _sendHeldHistory();

    final entries = _liveSubscriptions.entries.toList();
    final visibleChannelId = _visibleChannelsByOwner.isEmpty
        ? null
        : _visibleChannelsByOwner.values.last;
    if (visibleChannelId != null) {
      entries.sort((left, right) {
        final leftVisible =
            left.value.filter.tags['#h']?.contains(visibleChannelId) ?? false;
        final rightVisible =
            right.value.filter.tags['#h']?.contains(visibleChannelId) ?? false;
        if (leftVisible == rightVisible) return 0;
        return leftVisible ? -1 : 1;
      });
    }

    await _sendReplayBatches(entries, generation);
  }

  Future<void> _replayPendingClosedRetries(int generation) async {
    if (!_isActiveConnection(generation)) return;
    final entries = _pendingClosedRetries.entries
        .where((entry) => entry.value.generation == generation)
        .map(
          (entry) => MapEntry<String, _LiveSubscription>(
            entry.key,
            entry.value.subscription,
          ),
        )
        .toList();
    await _sendReplayBatches(entries, generation, pendingClosedRetries: true);
  }

  Future<void> _sendReplayBatches(
    List<MapEntry<String, _LiveSubscription>> entries,
    int generation, {
    bool pendingClosedRetries = false,
  }) async {
    for (var i = 0; i < entries.length; i += _replayBatchSize) {
      if (_rateLimitGate.isActive) await _rateLimitGate.wait();
      if (!_isActiveConnection(generation)) return;
      final batch = entries.sublist(
        i,
        min(i + _replayBatchSize, entries.length),
      );
      for (final entry in batch) {
        if (_liveSubscriptions[entry.key] != entry.value) continue;
        if (pendingClosedRetries) {
          final pendingRetry = _pendingClosedRetries[entry.key];
          if (pendingRetry?.subscription != entry.value ||
              pendingRetry?.generation != generation) {
            continue;
          }
          _pendingClosedRetries.remove(entry.key);
        }
        _sendLiveReq(entry.key, entry.value);
      }
      if (i + _replayBatchSize < entries.length) {
        await _replayDelay(_replayInterBatchDelay);
      }
    }
  }
}
