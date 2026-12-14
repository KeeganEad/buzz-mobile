part of 'relay_session.dart';

extension _RelaySessionBackgroundWork on RelaySessionNotifier {
  /// Starts the grace period after which the session disconnects in the
  /// background.
  void _pauseForBackground() {
    _backgroundedAt = _now();
    _pauses++;
    _keptConnectCheck?.cancel();
    _backgroundGraceTimer?.cancel();
    _backgroundGraceTimer = Timer(
      RelaySessionNotifier._backgroundGraceDuration,
      () => unawaited(_pauseAfterCallbacks()),
    );
  }

  /// A launch with no scene (a notification reply while terminated) starts
  /// in the background, and no lifecycle event says so. Without this the
  /// socket would stay open after the work and the first open would skip its
  /// reconnect. Only these two states are background: a foreground launch
  /// can build the session while still `inactive`.
  void _noteBackgroundLaunch() {
    if (_backgroundedAt == null &&
        switch (_lifecycleState()) {
          AppLifecycleState.detached || AppLifecycleState.paused => true,
          _ => false,
        }) {
      _pauseForBackground();
    }
  }

  Future<void> _pauseAfterCallbacks() async {
    final callbacks = _beforePauseCallbacks.values.toList();
    try {
      await Future.wait(callbacks.map((callback) => callback()));
    } catch (error) {
      debugPrint('Background cleanup failed: $error');
    }
    if (_backgroundedAt != null && _backgroundWorkHolds == 0) _pauseNow();
  }

  /// Reconnects on returning to the foreground, unless the socket stayed open
  /// through a short absence or for background work.
  void _resumeFromBackground(SessionStatus status, Ref ref) {
    _paused = false;
    final backgroundedAt = _backgroundedAt;
    _backgroundedAt = null;
    _backgroundGraceTimer?.cancel();
    _backgroundGraceTimer = null;

    final backgroundedLongEnoughToRequireReconnect =
        backgroundedAt != null &&
        _now().difference(backgroundedAt) >=
            RelaySessionNotifier._backgroundGraceDuration;
    // Keep a socket held open for background work: an OK may still come.
    final heldOpen = _backgroundWorkHolds > 0 && _socketConnected;
    if ((heldOpen || !backgroundedLongEnoughToRequireReconnect) &&
        status == SessionStatus.connected) {
      return;
    }
    // Keep a connect background work started that is still handshaking.
    // Replacing it would cost a second handshake, and the session reconciles
    // as usual when it connects. One that stalls is replaced soon after.
    if (_backgroundWorkHolds > 0 &&
        _connectStartedAt != null &&
        _backgroundWorkConnection == _connectionGeneration) {
      final generation = _connectionGeneration;
      _keptConnectCheck?.cancel();
      _keptConnectCheck = Timer(RelaySessionNotifier._keptConnectWait, () {
        if (_disposed ||
            _backgroundedAt != null ||
            _connectStartedAt == null ||
            generation != _connectionGeneration) {
          return;
        }
        _reconnectNow(ref);
      });
      return;
    }
    // A return from a brief inactive spell (Control Center) keeps an attempt
    // a network change just started, or its spread-out wait.
    if (backgroundedAt == null &&
        (_liveness.networkAttempt || _liveness.spreadReconnect)) {
      return;
    }

    _reconnectNow(ref);
  }

  void _reconnectNow(Ref ref) {
    // Cancel any in-flight reconnect backoff timer so we reconnect immediately
    // instead of waiting for the (possibly large) exponential delay. This
    // attempt replaces any a network change started.
    _endNetworkReconnect();
    _reconnectTimer?.cancel();
    _reconnectDelayMs = RelaySessionNotifier._baseReconnectDelayMs;
    final config = ref.read(relayConfigProvider);
    _connect(config);
  }

  /// Keeps the background grace period from disconnecting the session while
  /// the app does work in the background, such as sending a notification
  /// reply. Returns a callback that ends the hold; it also ends by itself
  /// after [maxHold]. When the last hold ends in the background, the usual
  /// grace period starts again.
  ///
  /// A grace disconnect already waiting on its before-pause callbacks checks
  /// for holds before it disconnects, so it can't cut off work that started
  /// after it began.
  void Function() _holdForBackgroundWork(Duration maxHold) {
    _backgroundWorkHolds++;
    var released = false;
    late final Timer limit;
    void release() {
      if (released) return;
      released = true;
      limit.cancel();
      _backgroundWorkHolds--;
      if (_backgroundWorkHolds == 0 && _backgroundedAt != null && !_paused) {
        onAppPaused();
      }
    }

    limit = Timer(maxHold, release);
    return release;
  }

  /// Connects for background work and waits up to [timeout] until the session
  /// can publish. Returns whether it can. Hold the session with
  /// [_holdForBackgroundWork] first, or the grace period may disconnect it.
  Future<bool> _connectForBackgroundWork(
    Duration timeout,
    SessionStatus status,
    Ref ref,
  ) async {
    if (_socketConnected) return true;
    if (_paused ||
        _reconnectTimer?.isActive == true ||
        status == SessionStatus.disconnected) {
      _paused = false;
      _endNetworkReconnect();
      _reconnectTimer?.cancel();
      _reconnectDelayMs = RelaySessionNotifier._baseReconnectDelayMs;
      unawaited(_connect(ref.read(relayConfigProvider)));
      _backgroundWorkConnection = _connectionGeneration;
    }
    var timedOut = false;
    await Future.doWhile(() async {
      if (_socketConnected || _disposed || timedOut) return false;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return true;
    }).timeout(timeout, onTimeout: () => timedOut = true);
    return _socketConnected;
  }
}
