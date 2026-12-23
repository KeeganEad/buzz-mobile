part of 'relay_session.dart';

extension RelayHistoryReads on RelaySessionNotifier {
  /// Retry a transient CLOSED once within the original history budget.
  /// A sibling read may have activated the gate while we backed off.
  Future<List<NostrEvent>> fetchHistoryWithRetry(
    NostrFilter filter, {
    required bool Function() isCurrent,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final context = _contextGeneration;
    final elapsed = Stopwatch()..start();
    try {
      return await fetchHistory(filter, timeout: timeout);
    } on RelayClosedException catch (error) {
      if (classifyRelayClosed(error.message) != RelayClosedClass.retryable) {
        rethrow;
      }
      final connection = _connectionGeneration;
      final delay = relayProviderRetry(0, error);
      if (delay == null || elapsed.elapsed + delay >= timeout) rethrow;
      await Future<void>.delayed(delay);
      final remaining = timeout - elapsed.elapsed;
      // Reconnect refreshes Activity. Never queue a retry for a new socket.
      if (!_isActiveConnection(connection) ||
          !_socketConnected ||
          context != _contextGeneration ||
          _rateLimitGate.isActive ||
          remaining <= Duration.zero ||
          !isCurrent()) {
        rethrow;
      }
      return fetchHistory(filter, timeout: remaining);
    }
  }
}

extension _RelaySessionLiveSubscriptions on RelaySessionNotifier {
  /// Records when each subscription that was live on the closing connection
  /// stopped being live, so the next replay can resume from there.
  ///
  /// Liveness ends at the last frame received, not at the close: after a
  /// device sleep the loss is only noticed on wake, and nothing arrived in
  /// between.
  void _markLiveSubscriptionsClosed() {
    final now = _now();
    final inbound = _lastInboundAt;
    final end = inbound == null || inbound.isAfter(now) ? now : inbound;
    final closedAt = end.millisecondsSinceEpoch ~/ 1000;
    for (final subscription in _liveSubscriptions.values) {
      if (!subscription.liveOnConnection) continue;
      subscription.liveOnConnection = false;
      subscription.liveUntil = closedAt;
    }
  }

  Future<void Function()> _subscribe(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
    void Function(RelaySubscriptionStatus status)? onStatusChanged,
    bool resumeSince = true,
  }) async {
    final (:ready, :cancel) = subscribeLive(
      filter,
      onEvent,
      onClosed: onClosed,
      onStatusChanged: onStatusChanged,
      resumeSince: resumeSince,
    );
    await ready;
    return cancel;
  }

  String _nextSubId(String prefix) {
    _subIdCounter++;
    return '$prefix-$_subIdCounter';
  }

  void _sendLiveReq(String subId, _LiveSubscription subscription) {
    if (subscription.reqGeneration == _connectionGeneration) {
      subscription.ambiguousGeneration = _connectionGeneration;
    }
    subscription.reqGeneration = _connectionGeneration;
    _sendReq(subId, subscription.replayFilter);
  }

  void _sendReq(String subId, NostrFilter filter) {
    _socket?.send(['REQ', subId, ...filter.toReqFilters()]);
  }

  void _sendHeldHistory() {
    for (final MapEntry(key: subId, value: sub)
        in _historySubscriptions.entries) {
      final filter = sub.heldFilter;
      if (filter == null) continue;
      sub.heldFilter = null;
      _sendReq(subId, filter);
    }
  }

  void _sendClose(String subId) {
    _socket?.send(['CLOSE', subId]);
  }

  void _unsubscribe(String subId) {
    final subscription = _liveSubscriptions[subId];
    if (subscription == null) return;
    _removeLiveSubscription(subId, subscription);
    // Only a REQ sent on this authenticated socket has anything to close.
    if (_socketConnected &&
        subscription.reqGeneration == _connectionGeneration) {
      _sendClose(subId);
    }
  }

  void _removeLiveSubscription(String subId, _LiveSubscription subscription) {
    if (_liveSubscriptions[subId] != subscription) return;
    _liveSubscriptions.remove(subId);
    _pendingClosedRetries.remove(subId);
    subscription.closedRetryTimer?.cancel();
    subscription.closedRetryTimer = null;
    _recentDeliveryKeys.removeWhere((key) => key.startsWith('$subId:'));
  }

  void _resetClosedRetry(_LiveSubscription subscription) {
    subscription.closedRetryAttempt = 0;
    subscription.closedRetryTimer?.cancel();
    subscription.closedRetryTimer = null;
  }

  void _cancelAllClosedRetries() {
    _pendingClosedRetries.clear();
    for (final subscription in _liveSubscriptions.values) {
      subscription.closedRetryTimer?.cancel();
      subscription.closedRetryTimer = null;
    }
  }

  void _resetAllClosedRetries() {
    _pendingClosedRetries.clear();
    for (final subscription in _liveSubscriptions.values) {
      _resetClosedRetry(subscription);
    }
  }
}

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
