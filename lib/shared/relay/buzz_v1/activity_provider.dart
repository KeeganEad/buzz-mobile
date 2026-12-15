import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../features/activity/inbox_local_state_provider.dart';
import '../../../features/channels/channel.dart';
import '../../../features/channels/channel_mutes/channel_mutes_provider.dart';
import '../../../features/channels/channel_unread.dart';
import '../../../features/channels/channels_provider.dart';
import '../../../features/channels/unread_badge/observed_unread_event.dart';
import '../../hosted/builderlab_account.dart' show AccountFailure;
import '../../hosted/hosted_relay_auth.dart'
    show hostedHttpClientFactoryProvider;
import '../../read_state/read_state_format.dart' show threadContextKey;
import '../../read_state/read_state_provider.dart'
    show ReadStateState, nipRsSettledProvider, readStateProvider;
import '../app_lifecycle_provider.dart';
import '../media_disk_cache.dart' show mediaCacheRootProvider;
import '../nip11_document.dart';
import '../relay_http_query_client.dart';
import '../relay_provider.dart';
import '../relay_session.dart' show relaySessionProvider;
import '../relay_session_types.dart' show SessionStatus;
import '../../theme/theme_provider.dart' show savedPrefsProvider;
import 'activity_api.dart';
import 'activity_carryover.dart';
import 'activity_client.dart';
import 'activity_flags.dart';
import 'activity_heal.dart';
import 'activity_mute_follower.dart';
import 'activity_store.dart';
import 'activity_switch.dart';

export 'activity_switch.dart';

/// Whether the relay at [origin] advertises `buzz_v1` version 2 in its
/// NIP-11 document. Throws when the document can't be read: a
/// [Nip11StatusException] when the relay answered with another status.
/// [canSend], checked as the request goes out, holds back one still waiting
/// for its sign-in headers once it says no.
typedef BuzzV1Discovery =
    Future<bool> Function(Uri origin, {bool Function()? canSend});

/// Read as the relay session reads NIP-11 for its snapshot: through the
/// hosted relay client, which adds sign-in headers only for a relay that
/// requires them.
final buzzV1DiscoveryProvider = Provider<BuzzV1Discovery>(
  (ref) => (origin, {canSend}) async {
    final client = ref.read(hostedHttpClientFactoryProvider)(canSend: canSend);
    try {
      return buzzV1Advertised(
        await fetchNip11Document(
          client,
          origin.replace(path: '/'),
          followRedirects: false,
        ),
      );
    } finally {
      client.close();
    }
  },
);

/// Where the list for a [activityStorageKey] is saved: a file under the
/// caches root, or nowhere when there is none (isolated tests).
final buzzV1ActivityStorageProvider =
    Provider<ActivityStorage Function(String key)>(
      (ref) =>
          (key) => SqliteActivityStorage(
            ref
                .read(mediaCacheRootProvider.future)
                .then(
                  (root) =>
                      root == null ? null : activityStorageFile(root, key),
                ),
          ),
    );

/// Where the one-time flags for a [activityStorageKey] are kept: the app's
/// preferences, beside the NIP-RS journal, not the caches directory.
final buzzV1ActivityFlagsProvider =
    Provider<ActivityFlagStorage Function(String key)>(
      (ref) =>
          (key) => PrefsActivityFlagStorage(ref.read(savedPrefsProvider), key),
    );

/// Jitter for reconnect waits and read backoff.
final buzzV1RandomProvider = Provider<math.Random>((ref) => math.Random());

/// The list's relay unreads for the active community, or null while they
/// are off: not built in, no signing key, the relay doesn't advertise them,
/// or discovery hasn't answered yet. Nothing reads this yet; it keeps the
/// list current on start, resume, reconnect and join.
final buzzV1ActivityProvider =
    NotifierProvider<BuzzV1ActivityNotifier, ActivityState?>(
      BuzzV1ActivityNotifier.new,
    );

class BuzzV1ActivityNotifier extends Notifier<ActivityState?> {
  _ActivityBinding? _binding;

  @override
  ActivityState? build() {
    _binding = null;
    if (!BuzzV1ActivitySwitch.enabled) return null;
    final config = ref.watch(relayConfigProvider);
    final nsec = config.nsec;
    final pubkey = pubkeyFromNsec(nsec);
    if (nsec == null || nsec.isEmpty || pubkey == null) return null;
    final base = Uri.tryParse(config.baseUrl);
    final web =
        base != null && (base.isScheme('https') || base.isScheme('http'));
    if (!web || base.host.isEmpty) return null;
    final origin = Uri.parse(base.origin);

    final random = ref.read(buzzV1RandomProvider);
    final carrySource = ref.read(buzzV1CarrySourceProvider);
    // Marks wait for NIP-RS, whose unread state the relay's first list read
    // would otherwise start counting from. Once settled the gate stays open
    // for this person on this relay: a later failed read leaves what was
    // read, and must not hold marks again. The carryover and heal read what
    // NIP-RS shows, so they follow it live: while it reloads they wait.
    final settled = ValueNotifier(ref.read(nipRsSettledProvider));
    final settledNow = ValueNotifier(settled.value);
    ref.onDispose(settled.dispose);
    ref.onDispose(settledNow.dispose);
    late final _ActivityBinding binding;
    ref.listen(nipRsSettledProvider, (_, next) {
      if (next) settled.value = true;
      settledNow.value = next;
      binding.stepsTrigger();
    });
    ref.listen(buzzV1CarryChangesProvider, (_, _) => binding.stepsTrigger());
    binding = _ActivityBinding(
      random: random,
      // A discovery waiting on sign-in when the app leaves isn't sent.
      discover: () => ref.read(buzzV1DiscoveryProvider)(
        origin,
        canSend: () => binding.sending,
      ),
      connect: (onRefused) {
        late final ActivityStore store;
        final client = BuzzV1Client(
          relayOrigin: origin,
          nsec: nsec,
          pubkey: pubkey,
          http: RelayHttpQueryClient(
            // A request waiting on sign-in when the app leaves, or when the
            // relay asks for a wait, isn't sent.
            client: ref.read(hostedHttpClientFactoryProvider)(
              canSend: () => store.sending,
            ),
          ),
        );
        final key = activityStorageKey(pubkey, config.baseUrl);
        store = ActivityStore(
          read: client.activity,
          write: client.readState,
          gates: [settled],
          onRefused: onRefused,
          storage: ref.read(buzzV1ActivityStorageProvider)(key),
          flags: ref.read(buzzV1ActivityFlagsProvider)(key),
          random: random,
        );
        return _ActivityParts(
          store: store,
          heal: ActivityHeal(
            store: store,
            source: _ReadStateHealSource(ref, settledNow),
            random: random,
          ),
          carryover: ActivityCarryover(
            store: store,
            source: carrySource,
            settled: settledNow,
            random: random,
          ),
          mutes: ActivityMuteFollower(
            store: store,
            muted: carrySource.muted,
            random: random,
          ),
          close: client.close,
        );
      },
      onState: (next) {
        if (_binding == binding) state = next;
      },
    );
    _binding = binding;
    ref.onDispose(binding.dispose);

    if (!ref.read(appForegroundProvider)) binding.backgrounded();
    bool connectedNow() =>
        ref.read(relaySessionProvider).status == SessionStatus.connected;
    var connections = 0;
    // Foreground, not every `resumed`: Control Center, a system alert or the
    // app switcher pass through `inactive` without leaving the app.
    ref.listen(appForegroundProvider, (was, foreground) {
      if (!foreground) return binding.backgrounded();
      if (was != false) return;
      binding.resuming();
      // Resume is published before the session hears it, as the channel
      // list finds. Let the session decide first: one that reconnects reads
      // when it connects, so reading here too would read twice.
      final before = connections;
      scheduleMicrotask(() {
        if (ref.mounted && connections == before && connectedNow()) {
          binding.resumedConnected();
        }
      });
    });
    var hadConnected = connectedNow();
    ref.listen(
      relaySessionProvider.select(
        (session) => session.status == SessionStatus.connected,
      ),
      (was, connected) {
        if (!connected || was == true) return;
        connections++;
        hadConnected ? binding.reconnected() : binding.connected();
        hadConnected = true;
      },
    );
    Future.microtask(binding.start);
    return null;
  }

  /// Brings the list up to date now: a `since` read, or page one. Shares a
  /// read already running. Does nothing while relay unreads are off or the
  /// app is in the background.
  Future<void> syncActivity() => _binding?.sync() ?? Future.value();

  /// Queues read-state marks for the relay: see [ActivityStore.send]. Each
  /// outcome is [IntentOutcome.unknown], and nothing is sent or queued,
  /// while relay unreads are off or when discovery doesn't find the relay's
  /// activity API (it failed, or the relay doesn't offer it).
  Future<List<IntentOutcome>> sendReadState(List<ReadIntent> intents) =>
      _binding?.send(intents) ??
      Future.value([for (final _ in intents) IntentOutcome.unknown]);
}

/// The store and the one-time steps that run over it.
class _ActivityParts {
  _ActivityParts({
    required this.store,
    required this.heal,
    required this.carryover,
    required this.mutes,
    required this.close,
  });

  final ActivityStore store;
  final ActivityHeal heal;
  final ActivityCarryover carryover;
  final ActivityMuteFollower mutes;
  final void Function() close;

  /// The carryover first: the mute follower waits for mutes to move, and
  /// the heal for a carryover settled in an earlier start.
  Future<void> run() async {
    await carryover.run();
    mutes.follow();
    await heal.run();
  }

  void dispose() {
    heal.dispose();
    carryover.dispose();
    mutes.dispose();
    store.dispose();
    close();
  }
}

/// Discovery, the store and the triggers for one person on one relay.
class _ActivityBinding {
  _ActivityBinding({
    required this.random,
    required this.discover,
    required this.connect,
    required this.onState,
  });

  final Future<bool> Function() discover;
  final _ActivityParts Function(VoidCallback onRefused) connect;

  /// Null when the list goes dark.
  final void Function(ActivityState?) onState;
  final math.Random random;

  _ActivityParts? _parts;
  VoidCallback? _listener;

  ActivityStore? get _store => _parts?.store;
  Future<ActivityStore?>? _opening;

  /// A list read was refused for good, so the relay may no longer offer
  /// `buzz_v1` to this person: discovery runs again, at the latest on the
  /// next trigger.
  bool _recheck = false;
  bool _rechecking = false;
  int _refusals = 0;

  /// The relay doesn't advertise `buzz_v1` version 2, or refused its NIP-11
  /// document for good: nothing to read until it reconnects or the provider
  /// rebuilds.
  bool _absent = false;

  /// The app came back to the foreground and hasn't read since: the next
  /// connection, or the session found still connected, reads once.
  bool _resuming = false;

  /// In the background a connection reads nothing; the next resume does.
  bool _background = false;

  /// Times the app has gone to the background: a discovery that spans one
  /// may have been dropped by it, so its failure is the app's, not the
  /// relay's.
  int _leaves = 0;
  bool _closed = false;

  /// Completes at the next resume, or at dispose: what waits for the
  /// foreground before it may ask the relay anything.
  Completer<void>? _foreground;

  /// Whether a request may go out now: in the foreground, not closed.
  bool get sending => !_background && !_closed;
  Timer? _jitter;
  Timer? _rediscover;
  int _discoveryFailures = 0;

  /// Opens that failed in the foreground, counted so the [send] calls
  /// already waiting share that outcome rather than each discovering again.
  /// A transport failure or timeout the app left before it answered isn't
  /// counted, even if it is back by then: it is asked again in the
  /// foreground. A status from the relay, or an account signed out or
  /// denied, counts however many leaves it spans. One that lands in the background isn't counted:
  /// the resume discovers again, and the marks waiting go with it.
  int _failedOpens = 0;

  /// [_leaves] when the open under way started: every call waiting on it
  /// judges whether the app left it against the same count.
  int _openLeaves = 0;

  /// Discovers once. A discovery that failed in a way that may clear by
  /// itself runs again after about 5 s, doubling to about 5 min, or sooner
  /// on the next trigger. A relay with no NIP-11 document (404, 410) counts
  /// as not offering `buzz_v1`; any other refusal, or an account signed out
  /// or denied, waits for the next trigger.
  Future<ActivityStore?> _open() => _opening ??= () async {
    final leaves = _openLeaves = _leaves;
    final bool advertised;
    try {
      advertised = await discover();
    } on Object catch (error) {
      debugPrint('buzz_v1 discovery failed: $error');
      _opening = null;
      final mayClear = _mayClear(error);
      // The relay or the account answered: a leave doesn't explain it.
      final answered = !mayClear || error is Nip11StatusException;
      if (!_background && (answered || leaves == _leaves)) _failedOpens++;
      if (error case Nip11StatusException(statusCode: 404 || 410)) {
        _waitForTrigger();
        _absent = true;
        _wakeForeground();
      } else if (mayClear) {
        _retryDiscovery();
      } else {
        _waitForTrigger();
      }
      return null;
    }
    _rediscover?.cancel();
    _discoveryFailures = 0;
    if (_closed) return null;
    if (!advertised) {
      _absent = true;
      _wakeForeground();
      return null;
    }
    final _ActivityParts parts;
    try {
      parts = connect(_refused);
    } on Object catch (error) {
      // Discovery answered; the next trigger builds the store again.
      debugPrint('buzz_v1 activity store failed to open: $error');
      _opening = null;
      if (!_background && leaves == _leaves) _failedOpens++;
      return null;
    }
    // Opened by a discovery that answered after the app left: it starts no
    // request until the resume, as one opened before would.
    if (_background) parts.store.pause();
    _parts = parts;
    final store = parts.store;
    void listener() {
      onState(store.state);
      unawaited(parts.run());
    }

    _listener = listener;
    store.addListener(listener);
    onState(store.state);
    return store;
  }();

  /// Whether a failed discovery may clear by itself: a transport error or
  /// timeout, a 408, 429 or 5xx, or an account briefly unavailable. Any
  /// other answer (a refusal, a document that isn't NIP-11 JSON, an account
  /// signed out or denied) waits for the next trigger.
  static bool _mayClear(Object error) => switch (error) {
    Nip11StatusException(:final statusCode) =>
      statusCode == 408 || statusCode == 429 || statusCode >= 500,
    AccountFailure() => error == AccountFailure.unavailable,
    FormatException() => false,
    _ => true,
  };

  /// The first read, unless the app started in the background: then the
  /// first resume reads.
  void start() {
    if (!_background) unawaited(sync());
  }

  /// One read, unless the app is in the background: checked again once
  /// discovery answers, and the store checks before each request.
  Future<void> sync() async {
    if (_closed || _absent || _background) return;
    if (_recheck) await _recheckAccess();
    if (_closed || _absent || _background) return;
    final store = _store ?? await _open();
    if (_closed || _background) return;
    await store?.sync();
    stepsTrigger();
  }

  /// A one-time step may be due: the list answered, NIP-RS settled, or the
  /// mutes or channel list changed.
  void stepsTrigger() {
    if (!_closed) unawaited(_parts?.run() ?? Future.value());
  }

  /// Hands marks to the store in the order [send] was called, however long
  /// each waits for discovery or the foreground: a later call never
  /// overtakes an earlier one, which could reverse two marks of one
  /// conversation.
  Future<void> _sendTurn = Future.value();

  Future<List<IntentOutcome>> send(List<ReadIntent> intents) async {
    // Copied now: a caller may reuse its list while this call waits.
    final owned = List.of(intents);
    final failedOpens = _failedOpens;
    final turn = Completer<void>();
    final earlier = _sendTurn;
    _sendTurn = turn.future;
    final Future<List<IntentOutcome>> outcomes;
    try {
      await earlier;
      final (:store, :opening) = await _storeForSend(failedOpens);
      if (store == null) {
        return [for (final _ in owned) IntentOutcome.unknown];
      }
      // Marks wait for a list read: a store opened here reads now rather
      // than at the next trigger.
      if (opening) unawaited(store.sync());
      // Queued now, in turn; the next call may go once it is.
      outcomes = store.send(owned);
    } finally {
      turn.complete();
    }
    return outcomes;
  }

  /// The store, opened if need be, and whether this call opened it. An
  /// open already under way reads when it ends. Discovery waits for the
  /// foreground, as every request does: a mark made in the background with
  /// no store yet is held until the resume, as is one whose discovery
  /// failed in transit after the app left it. Null when the relay is gone or
  /// offers nothing, or when an open failed after the call was made in a way
  /// [_failedOpens] counts ([failedOpens] is the count it saw then): it
  /// shares that outcome.
  Future<({ActivityStore? store, bool opening})> _storeForSend(
    int failedOpens,
  ) async {
    while (true) {
      while (_background && _store == null && !_closed && !_absent) {
        await (_foreground ??= Completer<void>()).future;
      }
      final opening = _store == null && _opening == null;
      final shared = _store == null && _failedOpens != failedOpens;
      // One already under way is judged by when it started.
      final leaves = _opening != null ? _openLeaves : _leaves;
      final store = _closed || _absent || shared
          ? null
          : _store ?? await _open();
      // An open the app left while it ran is asked again in the foreground.
      final left = _background || leaves != _leaves;
      if (store != null || !left || _closed || _absent) {
        return (store: store, opening: opening);
      }
    }
  }

  void _refused() {
    _refusals++;
    _recheck = true;
    unawaited(_recheckAccess());
  }

  /// Discovery again after a refusal. A relay that no longer advertises
  /// `buzz_v1` is dark: the list and its saved copy go, so nothing stale
  /// lingers. One that still does keeps its list, stale, and reads what was
  /// asked while the refused read was out. A discovery that fails waits for
  /// the next trigger.
  /// In the background it asks nothing: [_recheck] stays set for the next
  /// foreground [sync]. While resuming it ends the store's wait but reads
  /// nothing itself: the resume's own read follows, and a mark applied
  /// before it reads its own.
  Future<void> _recheckAccess() async {
    if (_rechecking || _closed) return;
    _rechecking = true;
    try {
      while (_recheck && !_closed && !_background) {
        final store = _store;
        final seen = _refusals;
        final advertised = await _discoverAgain();
        if (_closed) return;
        // A refusal since discovery began may postdate its answer: ask again.
        if (seen != _refusals) continue;
        _recheck = false;
        if (!identical(_store, store)) continue;
        if (!advertised) {
          _goDark();
        } else {
          store?.accessConfirmed(pump: !_resuming);
        }
      }
    } on Object catch (error) {
      debugPrint('buzz_v1 discovery after a refusal failed: $error');
    } finally {
      _rechecking = false;
    }
  }

  /// Discovery, where no NIP-11 document at all (404, 410) means the relay
  /// offers nothing.
  Future<bool> _discoverAgain() async {
    try {
      return await discover();
    } on Nip11StatusException catch (error) {
      if (error.statusCode == 404 || error.statusCode == 410) return false;
      rethrow;
    }
  }

  void _goDark() {
    final parts = _parts;
    if (parts == null) return;
    if (_listener case final listener?) parts.store.removeListener(listener);
    parts.store.clear();
    parts.dispose();
    _parts = null;
    _listener = null;
    _opening = null;
    _absent = true;
    onState(null);
  }

  void _waitForTrigger() {
    _rediscover?.cancel();
    _discoveryFailures = 0;
  }

  /// A discovery that failed after the app left waits for the resume.
  void _retryDiscovery() {
    if (_closed || _background) return;
    final seconds = math.min(300, 5 << math.min(_discoveryFailures, 6));
    _discoveryFailures++;
    _rediscover?.cancel();
    // Up to a quarter longer, so clients that failed together spread out.
    final wait = seconds * 1000 * (1 + random.nextDouble() / 4);
    _rediscover = Timer(
      Duration(milliseconds: wait.round()),
      () => unawaited(sync()),
    );
  }

  /// The first connection: discovery that failed offline runs now, as does
  /// the read of a resume that waited for it. Once the store exists, it
  /// retries its own failed reads.
  void connected() {
    if (_background) return;
    if (_resuming || (_store == null && _opening == null)) {
      _resuming = false;
      unawaited(sync());
    }
  }

  /// Back after a drop. Every client reconnects at once after a relay
  /// restart, so each waits a random 0-10 s first; a resume reads at once,
  /// since only this app came back. A restart may also have turned
  /// `buzz_v1` on, so a relay that lacked it is asked again.
  void reconnected() {
    if (_absent) {
      _absent = false;
      _opening = null;
    }
    _jitter?.cancel();
    if (_background) return;
    if (_resuming) {
      _resuming = false;
      unawaited(sync());
      return;
    }
    _jitter = Timer(
      Duration(milliseconds: random.nextInt(10001)),
      () => unawaited(sync()),
    );
  }

  /// Back in the foreground: one read, by [resumedConnected] or the next
  /// connection, whichever comes first.
  void resuming() {
    _background = false;
    _resuming = true;
    _store?.unpause();
    _wakeForeground();
  }

  /// The session was still connected after a resume: read now, unless a
  /// connection already did.
  void resumedConnected() {
    if (!_resuming) return;
    _resuming = false;
    unawaited(sync());
  }

  /// In the background no trigger reads: a reconnect wait, discovery retry
  /// or store retry still running is dropped, a read or discovery in flight
  /// starts no further request, a connection made meanwhile reads nothing,
  /// and the next resume reads instead.
  void backgrounded() {
    _background = true;
    _leaves++;
    _resuming = false;
    _jitter?.cancel();
    _rediscover?.cancel();
    _store?.pause();
  }

  void dispose() {
    _closed = true;
    _jitter?.cancel();
    _rediscover?.cancel();
    _parts?.dispose();
    _wakeForeground();
  }

  void _wakeForeground() {
    _foreground?.complete();
    _foreground = null;
  }
}

/// The heal's view of this device's NIP-RS state, read when it asks.
class _ReadStateHealSource implements HealSource {
  _ReadStateHealSource(this._ref, this._settled);

  final Ref _ref;
  final ValueListenable<bool> _settled;

  @override
  bool get settled => _settled.value;

  @override
  Map<String, int> own() => _ref.read(readStateProvider.notifier).ownContexts;

  /// A synced channel unread or a `msg:` force on this device, or an Inbox
  /// mark unread on the scope, each read once per scan. An Inbox mark saved
  /// before scopes existed names none, so it can't be matched to a row. An
  /// Inbox entry counts as in force whenever it exists: stale ones are
  /// pruned only while the inbox provider is watched, so this errs toward
  /// not healing.
  @override
  HandMarks marks() {
    final hand = _ref.read(readStateProvider.notifier).handMarkedUnread();
    final inbox = _ref.read(inboxLocalStateProvider).unreadScopes.values;
    final scopes = inbox.toSet();
    return (channelId, rootId) =>
        hand.covers(channelId, rootId) ||
        scopes.contains(rootId == null ? channelId : threadContextKey(rootId));
  }
}

/// What the carryover and the mute follower read of this device.
final buzzV1CarrySourceProvider = Provider<CarryoverSource>(
  _DeviceCarrySource.new,
);

/// Changes whenever what [buzzV1CarrySourceProvider] shows may have: the
/// mutes or the channel list. The unread history settling notifies
/// nothing; the carryover looks again on its own backoff.
final buzzV1CarryChangesProvider = Provider<Object?>(
  (ref) => (
    ref.watch(channelMutesProvider.select((mutes) => mutes.version)),
    ref.watch(channelsProvider),
  ),
);

/// NIP-RS, the channel list and the mutes, read when the carryover asks.
class _DeviceCarrySource implements CarryoverSource {
  _DeviceCarrySource(this._ref);

  final Ref _ref;

  ChannelsNotifier get _channels => _ref.read(channelsProvider.notifier);

  @override
  Set<String>? muted() {
    final mutes = _ref.read(channelMutesProvider);
    return mutes.isReady ? mutedChannelIdsOf(mutes) : null;
  }

  @override
  bool get confirmed => _channels.membershipsConfirmed;

  @override
  bool get evidenceReady =>
      _channels.unreadCatchUpSettled &&
      !_ref.read(unreadHistoryIncompleteProvider);

  /// Member channels the list shows, as the channel list highlights them.
  @override
  CarryInputs inputs() {
    final notifier = _channels;
    final readState = _ref.read(readStateProvider);
    final hidden = notifier.hiddenDmIds;
    final channels = [
      for (final channel
          in _ref.read(channelsProvider).value ?? const <Channel>[])
        if (channel.isMember &&
            !channel.isArchived &&
            !hidden.contains(channel.id))
          channel,
    ];
    final highlights = computeChannelListHighlights(
      channels: channels,
      readState: readState,
      channelsNotifier: notifier,
    );
    final forced = readState.locallyForcedChannelIds;
    final observed = notifier.observedUnreadEventsByChannel;
    return CarryInputs(
      contexts: readState.contexts,
      overridden: _ref.read(readStateProvider.notifier).activeChannelOverrides,
      channels: [
        for (final channel in channels)
          CarryChannel(
            id: channel.id,
            dm: channel.isDm,
            rowUnread: highlights.rowUnread.contains(channel.id),
            attention: highlights.attention.contains(channel.id),
            forced: forced.contains(channel.id),
            unreadThreads: _unreadThreads(
              channel.id,
              observed[channel.id]?.values ?? const [],
              readState,
            ),
          ),
      ],
    );
  }
}

/// Unread replies by root among [events]: the replies that earn attention,
/// which are the threads the client lists as unread.
Map<String, int> _unreadThreads(
  String channelId,
  Iterable<ObservedUnreadEvent> events,
  ReadStateState readState,
) {
  final threads = <String, int>{};
  for (final event in events) {
    final rootId = event.rootId;
    if (rootId == null || !event.attention) continue;
    final readAt = observedUnreadEventReadAt(
      event,
      channelId,
      readState.effectiveTimestamp,
    );
    if (readAt != null && event.createdAt <= readAt) continue;
    threads[rootId] = (threads[rootId] ?? 0) + 1;
  }
  return threads;
}
