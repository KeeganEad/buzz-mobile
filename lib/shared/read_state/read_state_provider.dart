import 'dart:async';
import 'dart:math' show max;

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../relay/buzz_v1/activity_provider.dart'
    show relayThreadFollowsProvider;
import '../relay/relay.dart';
import '../theme/theme_provider.dart';
import '../community/community_provider.dart';
import 'read_state_manager.dart';
import 'read_state_format.dart';
import 'read_state_time.dart';
import 'thread_follows_format.dart';

class ReadStateState {
  final bool isReady;
  final String? pubkey;
  final Map<String, int> contexts;
  final int version;
  final int retentionFloor;

  /// Whether the last read-state sync failed: the snapshot did not load or
  /// decode, or an update was not published.
  final bool syncFailed;

  /// Whether the relay refused read state for the rest of this session.
  /// Retrying cannot help; signing in again or restarting can.
  final bool syncUnsupported;

  /// Whether synced read state has not loaded yet, so a missing mark may
  /// only be unknown. First-landing baselines wait for it.
  final bool loadPending;

  /// Forced-unread contexts, each mapped to the channel it belongs to so
  /// channel tiles and badges can surface message-level forces: channels
  /// with a live synced manual unread (keyed by the channel id), and this
  /// device's own `msg:` forces.
  final Map<String, String> forcedUnreadContexts;

  /// Merged synced thread follow choices, by `<channel>:<root>` key.
  final Map<String, ThreadFollowChoice> threadFollows;

  /// Whether [threadFollows] may be missing entries.
  final bool threadFollowsIncomplete;

  /// The last publish or load failure, for the read-state error notice;
  /// null once a sync succeeds.
  final Object? syncError;

  /// Channels whose synced clear failed and still stands.
  final Set<String> failedClears;

  const ReadStateState({
    required this.isReady,
    required this.pubkey,
    required this.contexts,
    required this.version,
    this.forcedUnreadContexts = const {},
    this.retentionFloor = 0,
    this.threadFollows = const {},
    this.threadFollowsIncomplete = true,
    this.syncError,
    this.failedClears = const {},
    this.syncFailed = false,
    this.syncUnsupported = false,
    this.loadPending = false,
  });

  const ReadStateState.inert()
    : isReady = false,
      pubkey = null,
      contexts = const {},
      version = 0,
      retentionFloor = 0,
      syncFailed = false,
      syncUnsupported = false,
      loadPending = false,
      forcedUnreadContexts = const {},
      threadFollows = const {},
      threadFollowsIncomplete = true,
      syncError = null,
      failedClears = const {};

  /// Channels that should surface as unread because of a forced-unread flag —
  /// either forced directly, or containing a forced message.
  Set<String> get locallyForcedChannelIds =>
      forcedUnreadContexts.values.toSet();

  /// Whether this exact context (channel id or `msg:` key) is forced unread.
  bool isForcedUnread(String contextId) =>
      forcedUnreadContexts.containsKey(contextId);

  /// The read time for [contextId], at least the retention floor. The
  /// published floor can lag up to an hour, so a caller that must not reach
  /// past the cutoff passes [now], in Unix seconds, to floor it at that time.
  int? effectiveTimestamp(String contextId, {int? now}) {
    if (pubkey == null || retentionFloor == 0 || isOverrideContext(contextId)) {
      return contexts[contextId];
    }
    final floor = now == null
        ? retentionFloor
        : max(retentionFloor, readStateFloor(now));
    final stored = contexts[contextId];
    return stored == null || stored < floor ? floor : stored;
  }

  ReadStateState copyWithContext(String contextId, int timestamp) {
    final current = contexts[contextId] ?? 0;
    if (timestamp <= current) {
      return this;
    }

    return ReadStateState(
      isReady: isReady,
      pubkey: pubkey,
      contexts: Map.unmodifiable({...contexts, contextId: timestamp}),
      version: version + 1,
      retentionFloor: retentionFloor,
      forcedUnreadContexts: forcedUnreadContexts,
      threadFollows: threadFollows,
      threadFollowsIncomplete: threadFollowsIncomplete,
      syncError: syncError,
      failedClears: failedClears,
      syncFailed: syncFailed,
      syncUnsupported: syncUnsupported,
      loadPending: loadPending,
    );
  }
}

class ReadStateNotifier extends Notifier<ReadStateState> {
  final _snapshotRevision = ValueNotifier(0);
  ReadStateManager? _manager;
  bool _isInitialized = false;
  // Device-local `msg:` forces: their channel, their thread root, and the
  // merged frontier covering the message when it was set.
  // [channelCatchUp]: whether `activity:<channel>` covers the message too.
  final Map<
    String,
    ({
      String channelId,
      String? threadRootId,
      bool channelCatchUp,
      int baseline,
    })
  >
  _forcedUnreadContexts = {};

  @override
  ReadStateState build() {
    _manager?.dispose(flushPending: false);
    _manager = null;
    _isInitialized = false;
    _forcedUnreadContexts.clear();

    final relayConfig = ref.watch(relayConfigProvider);
    // Watch the session notifier, not its state: a status change (app resume,
    // reconnect) must not rebuild the manager and drop session-local forced
    // unread flags. The listener below re-syncs on reconnect instead.
    ref.watch(relaySessionProvider.notifier);
    ref.watch(activeCommunityProvider.select((value) => value.value?.id));

    final nsec = relayConfig.nsec?.trim();
    if (nsec == null || nsec.isEmpty) {
      return const ReadStateState.inert();
    }

    final signedRelay = SignedEventRelay(
      session: ref.read(relaySessionProvider.notifier),
      nsec: nsec,
    );
    final pubkey = ref.watch(_readStatePubkeyProvider);
    if (pubkey == null) return const ReadStateState.inert();
    final crypto = ref.watch(readStateCryptoProvider);
    if (crypto == null) {
      return const ReadStateState.inert();
    }

    final prefs = ref.read(savedPrefsProvider);
    late final ReadStateManager manager;
    manager = ReadStateManager(
      pubkey: pubkey,
      relayUrl: relayConfig.baseUrl,
      prefs: prefs,
      crypto: crypto,
      relaySession: ref.read(relaySessionProvider.notifier),
      signedEventRelay: signedRelay,
      remoteEnabled: true,
      onChanged: () => _emitManagerState(manager),
      onSnapshotChanged: () {
        if (_manager == manager) _snapshotRevision.value++;
      },
      onSavedFollowsChanged: () {
        if (_manager == manager) {
          ref.read(savedThreadFollowsSignalProvider.notifier).notify();
        }
      },
      relayFollows: () => ref.read(relayThreadFollowsProvider),
      isConnected: () =>
          ref.read(relaySessionProvider).status == SessionStatus.connected,
    );
    _manager = manager;
    // Expiry is semantic even on an idle screen with no incoming events.
    final floorTimer = Timer.periodic(const Duration(minutes: 1), (_) {
      if (_manager != manager) return;
      manager.maintainOverrideClock();
      _emitManagerState(manager, quiet: true);
    });

    ref.onDispose(() {
      floorTimer.cancel();
      manager.dispose();
      if (_manager == manager) {
        _manager = null;
      }
    });

    ref.listen(
      relayThreadFollowsProvider,
      (_, _) => _emitManagerState(manager, quiet: true),
    );

    ref.listen(appLifecycleProvider, (_, next) {
      if (next == AppLifecycleState.paused ||
          next == AppLifecycleState.detached ||
          next == AppLifecycleState.hidden) {
        unawaited(manager.flush(foldViewportReads: true));
      } else if (next == AppLifecycleState.resumed) {
        manager.maintainOverrideClock();
        // Decided: while an unreadable marker blocks Mark unread, keep Retry
        // visible. Recheck only on a Retry tap or reconnect. Network failures
        // can still retry on resume.
        unawaited(manager.retrySync(automatic: true));
      }
    });

    ref.listen(relaySessionProvider, (prev, next) {
      if (prev?.status != SessionStatus.connected &&
          next.status == SessionStatus.connected) {
        unawaited(manager.reinitializeRemote());
      } else if (prev?.status == SessionStatus.connected) {
        manager.liveInterrupted();
      }
    });

    if (manager.recoveredViewportFold case final fold?) {
      WidgetsBinding.instance.addPostFrameCallback((_) => fold());
    }
    Future.microtask(() async {
      await manager.initialize();
      if (_manager != manager) return;
      _isInitialized = true;
      _emitManagerState(manager);
    });

    return _stateFromManager(manager, isReady: false);
  }

  /// Advance a context's read marker. Clears the forced-unread flag for
  /// exactly this context, if any. An explicit channel-level "Mark read"
  /// (channel tile/menu) should pass [clearForcedMessages] so message-level
  /// forces inside the channel are released too; the automatic read on
  /// channel open must not, so a message deliberately marked unread stays
  /// unread until acted on.
  ///
  /// [explicit] marks a user's Mark read: a `msg:` frontier is published
  /// only then, so other devices see it. A channel read also ends that
  /// channel's synced manual unread.
  void markContextRead(
    String contextId,
    int unixTimestamp, {
    bool clearForcedMessages = false,
    bool explicit = false,
    bool fromReadingDwell = false,
    bool fromOpen = false,
  }) {
    var removed = _forcedUnreadContexts.remove(contextId) != null;
    if (clearForcedMessages) {
      final before = _forcedUnreadContexts.length;
      _forcedUnreadContexts.removeWhere(
        (_, force) => force.channelId == contextId,
      );
      removed = removed || _forcedUnreadContexts.length != before;
    }
    _currentManager?.markContextRead(
      contextId,
      unixTimestamp,
      explicit: explicit,
      fromReadingDwell: fromReadingDwell,
      fromOpen: fromOpen,
    );
    if (removed) _refreshForcedState();
    if (explicit) clearCovered(scope: contextId);
  }

  /// Read precisely the messages represented by one grouped Inbox action.
  void markMessagesRead(Map<String, int> messages) {
    final manager = _currentManager;
    if (manager == null) return;
    final before = _forcedUnreadContexts.length;
    for (final id in messages.keys) {
      _forcedUnreadContexts.remove(msgContextKey(id));
    }
    if (!manager.markMessagesRead(messages) &&
        before != _forcedUnreadContexts.length) {
      _refreshForcedState();
    }
  }

  /// Ends the device-local marks a read covers, whether or not a frontier
  /// moved (NIP-RS Clearing): [displayed] messages, and for a catch-up or
  /// explicit read [scope], a channel's top-level messages or a
  /// `thread:<root>`'s replies. [onScreen] messages, still shown since the
  /// last read, keep their marks so marking one unread in place holds.
  void clearCovered({
    String? scope,
    Iterable<String> displayed = const [],
    Set<String> onScreen = const {},
  }) {
    final shown = displayed.map(msgContextKey).toSet();
    final kept = onScreen.map(msgContextKey).toSet();
    final root = scope != null && scope.startsWith(threadContextPrefix)
        ? scope.substring(threadContextPrefix.length)
        : null;
    final before = _forcedUnreadContexts.length;
    _forcedUnreadContexts.removeWhere(
      (contextId, force) =>
          shown.contains(contextId) ||
          !kept.contains(contextId) &&
              (root != null
                  ? force.threadRootId == root
                  : force.channelId == scope && force.threadRootId == null),
    );
    if (_forcedUnreadContexts.length != before) _refreshForcedState();
  }

  /// Mark a context unread. A channel id is synchronized whole-channel
  /// state, published to the user's other devices. A `msg:` key stays on
  /// this device, until it is read here or the synced frontier covering the
  /// message moves past where it was, on any device. Returns false when the
  /// action failed and nothing changed. [channelCatchUp] says whether
  /// channel catch-up reads the message (see `readByChannelCatchUp`).
  bool markContextUnread(
    String contextId, {
    required String channelId,
    String? threadRootId,
    bool channelCatchUp = false,
  }) {
    final manager = _currentManager;
    if (manager == null) return false;
    if (contextId == channelId) return manager.markChannelUnread(channelId);
    _forcedUnreadContexts[contextId] = (
      channelId: channelId,
      threadRootId: threadRootId,
      channelCatchUp: channelCatchUp,
      baseline: _coveringFrontier(
        manager,
        contextId: contextId,
        channelId: channelId,
        threadRootId: threadRootId,
        channelCatchUp: channelCatchUp,
      ),
    );
    _refreshForcedState();
    return true;
  }

  /// Could advancing this frontier release a hidden local message mark?
  bool coversUndisplayedMark(
    String channelId,
    String frontier,
    Map<String, int> displayed,
  ) {
    for (final entry in state.forcedUnreadContexts.entries) {
      if (entry.value != channelId ||
          !entry.key.startsWith(msgContextPrefix) ||
          displayed.containsKey(entry.key.substring(msgContextPrefix.length))) {
        continue;
      }
      if (frontier == channelId) return true;
      final force = _forcedUnreadContexts[entry.key];
      if (force == null) continue;
      final root = force.threadRootId;
      if (root != null && frontier == threadContextKey(root)) return true;
      if (force.channelCatchUp && frontier == activityContextKey(channelId)) {
        return true;
      }
    }
    return false;
  }

  /// End a manual unread without moving any read marker. Reading to the
  /// bottom of a channel the reader marked unread uses this: it ends the
  /// manual unread but must not read mentions or replies the reader has not
  /// seen.
  /// A synced clear refused for an incomplete view is retried after the next
  /// usable sync, if the mark is unchanged.
  /// Returns false when a synced clear failed. A pending retry keeps
  /// [ReadStateState.syncFailed] set even without a transport error.
  bool clearForcedUnread(String contextId, {bool automatic = false}) {
    if (_forcedUnreadContexts.remove(contextId) != null) {
      _refreshForcedState();
      return true;
    }
    return _currentManager?.clearChannelOverride(
          contextId,
          reading: true,
          automatic: automatic,
        ) ??
        true;
  }

  /// The channels whose synced unread is in force. Empty before the manager
  /// exists.
  Set<String> get activeChannelOverrides =>
      _manager?.activeChannelOverrides ?? const {};

  /// Record an explicit follow or unfollow; see [ReadStateManager]. Returns
  /// false when it could not be recorded.
  Future<bool> setThreadFollow(String channelId, String rootId, bool follow) =>
      _currentManager?.setThreadFollow(channelId, rootId, follow) ??
      Future.value(false);

  /// The confirmed synced choices, and the ones of them made on this device,
  /// to send to the relay. Null unless read state is [pubkey]'s on [relayUrl].
  SyncedFollows? followsToSend(String pubkey, String relayUrl) {
    final manager = _manager;
    if (manager?.pubkey != pubkey || manager?.relayUrl != relayUrl) return null;
    return manager!.savedThreadFollows;
  }

  /// See [ReadStateFollows.threadFollowsReady].
  bool get threadFollowsReady => _manager?.threadFollowsReady ?? false;

  /// See [ReadStateManager.importLegacyFollows].
  Future<Set<String>> importLegacyFollows(Map<String, bool> choices) =>
      _currentManager?.importLegacyFollows(choices) ?? Future.value(const {});

  /// The newest merged frontier covering a `msg:` context, without the
  /// retention floor: the floor moves with the clock, not with reading.
  static int _coveringFrontier(
    ReadStateManager manager, {
    required String contextId,
    required String channelId,
    required String? threadRootId,
    required bool channelCatchUp,
  }) {
    final contexts = manager.effectiveContexts;
    return maxReadAt([
          contexts[channelId],
          contexts[contextId],
          if (threadRootId != null) ...[
            contexts[threadContextKey(threadRootId)],
            contexts[threadActivityContextKey(threadRootId)],
          ],
          if (channelCatchUp) contexts[activityContextKey(channelId)],
        ]) ??
        0;
  }

  void _refreshForcedState() {
    final manager = _manager;
    if (manager == null) return;
    state = _stateFromManager(
      manager,
      isReady: _isInitialized,
      previousVersion: state.version,
    );
  }

  /// Publishes pending read markers now instead of after the usual delay.
  Future<void> flush() async => _manager?.flush();

  void seedContextRead(String contextId, int unixTimestamp) {
    _currentManager?.seedContextRead(contextId, unixTimestamp);
  }

  /// Seed the first channel-list landing once, durably across restarts.
  void seedContextsRead(Map<String, int> contexts) {
    _currentManager?.seedInitialContextsRead(contexts);
  }

  /// Retry a failed read-state sync now.
  Future<void> retrySync() async => _currentManager?.retrySync();

  /// The manager for the current identity and community. A dependency change
  /// retires the old manager before the rebuild that creates the next one, so
  /// an action in that gap first runs the pending rebuild instead of being
  /// dropped.
  ReadStateManager? get _currentManager {
    // Reading state runs a pending rebuild.
    if (_manager == null) state.pubkey;
    return _manager;
  }

  void _emitManagerState(ReadStateManager manager, {bool quiet = false}) {
    if (_manager != manager) return;
    final advances = manager.drainSyncedAdvances();
    for (final contextId in advances) {
      _forcedUnreadContexts.remove(contextId);
    }
    // A device-local force ends once the merged frontier covering it moves
    // past where it was, whichever device moved it.
    _forcedUnreadContexts.removeWhere(
      (contextId, force) =>
          _coveringFrontier(
            manager,
            contextId: contextId,
            channelId: force.channelId,
            threadRootId: force.threadRootId,
            channelCatchUp: force.channelCatchUp,
          ) >
          force.baseline,
    );
    final next = _stateFromManager(
      manager,
      isReady: _isInitialized,
      previousVersion: state.version,
    );
    // The clock tick publishes only a real change. The retention floor moves
    // every second, so the tick counts it once per hour.
    if (quiet && _sameApartFromClock(state, next)) return;
    state = next;
  }

  static bool _sameApartFromClock(ReadStateState a, ReadStateState b) =>
      a.isReady == b.isReady &&
      a.pubkey == b.pubkey &&
      a.retentionFloor ~/ 3600 == b.retentionFloor ~/ 3600 &&
      mapEquals(a.contexts, b.contexts) &&
      mapEquals(a.forcedUnreadContexts, b.forcedUnreadContexts) &&
      mapEquals(a.threadFollows, b.threadFollows) &&
      a.threadFollowsIncomplete == b.threadFollowsIncomplete &&
      identical(a.syncError, b.syncError) &&
      a.syncUnsupported == b.syncUnsupported &&
      a.syncFailed == b.syncFailed &&
      a.loadPending == b.loadPending &&
      setEquals(a.failedClears, b.failedClears);

  ReadStateState _stateFromManager(
    ReadStateManager manager, {
    required bool isReady,
    int? previousVersion,
  }) {
    return ReadStateState(
      isReady: isReady,
      pubkey: manager.pubkey,
      retentionFloor: readStateFloor(dateTimeToUnixSeconds(clock.now())!),
      contexts: manager.effectiveContexts,
      version: (previousVersion ?? 0) + 1,
      forcedUnreadContexts: Map.unmodifiable({
        for (final channelId in manager.activeChannelOverrides)
          channelId: channelId,
        for (final MapEntry(key: contextId, value: force)
            in _forcedUnreadContexts.entries)
          contextId: force.channelId,
      }),
      threadFollows: Map.unmodifiable(manager.threadFollows),
      threadFollowsIncomplete: manager.threadFollowsIncomplete,
      syncError: manager.syncError,
      syncFailed: manager.syncFailed,
      syncUnsupported: manager.remoteUnsupported,
      loadPending: manager.loadPending,
      failedClears: manager.failedClears,
    );
  }
}

final readStateProvider = NotifierProvider<ReadStateNotifier, ReadStateState>(
  ReadStateNotifier.new,
);

/// Queue and HTTP dispatch both check this live verdict. Losing a snapshot
/// invalidates only this provider, without rebuilding the channel list.
final nipRsSettledProvider = Provider<bool>((ref) {
  final state = ref.watch(readStateProvider);
  final notifier = ref.read(readStateProvider.notifier);
  final signal = notifier._snapshotRevision;
  void changed() => ref.invalidateSelf();
  signal.addListener(changed);
  ref.onDispose(() => signal.removeListener(changed));
  return state.isReady &&
      !state.loadPending &&
      notifier._manager?.snapshotRead == true;
});

/// Bumped whenever durably saved or remote NIP-RS thread follow choices change,
/// without rebuilding screens watching [readStateProvider].
final savedThreadFollowsSignalProvider =
    NotifierProvider<SavedThreadFollowsSignal, int>(
      SavedThreadFollowsSignal.new,
    );

class SavedThreadFollowsSignal extends Notifier<int> {
  @override
  int build() => 0;

  void notify() => state++;
}

/// The channels the reader marked unread themselves. Read state publishes a
/// new value on every read-marker advance; this one notifies only when the
/// set of marked channels changes.
final forcedUnreadChannelIdsProvider =
    NotifierProvider<_ForcedUnreadChannelIds, Set<String>>(
      _ForcedUnreadChannelIds.new,
    );

class _ForcedUnreadChannelIds extends Notifier<Set<String>> {
  @override
  bool updateShouldNotify(Set<String> previous, Set<String> next) =>
      !setEquals(previous, next);

  @override
  Set<String> build() =>
      ref.watch(readStateProvider.select((r) => r.locallyForcedChannelIds));
}

String? _normalizePubkey(String? value) {
  final normalized = value?.trim().toLowerCase();
  if (normalized == null || normalized.isEmpty) {
    return null;
  }
  return normalized;
}

final _readStatePubkeyProvider = Provider<String?>((ref) {
  final active = ref.watch(activeCommunityProvider).value;
  final config = ref.watch(relayConfigProvider);
  return _normalizePubkey(active?.pubkey) ??
      _normalizePubkey(pubkeyFromNsec(config.nsec?.trim()));
});

/// Retains read-state encryption material across connection status changes.
final readStateCryptoProvider = Provider<ReadStateCrypto?>((ref) {
  final config = ref.watch(relayConfigProvider);
  final pubkey = ref.watch(_readStatePubkeyProvider);
  final nsec = config.nsec?.trim();
  if (nsec == null || nsec.isEmpty || pubkey == null) return null;
  return ReadStateCrypto.tryCreate(nsec: nsec, pubkey: pubkey);
});
