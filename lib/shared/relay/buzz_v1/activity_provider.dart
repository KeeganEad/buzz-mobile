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
import '../../hosted/hosted_relay_auth.dart'
    show hostedHttpClientFactoryProvider;
import '../../read_state/read_state_format.dart' show threadContextKey;
import '../../read_state/read_state_provider.dart'
    show ReadStateState, nipRsSettledProvider, readStateProvider;
import '../../theme/theme_provider.dart' show savedPrefsProvider;
import '../app_lifecycle_provider.dart';
import '../nip11_document.dart';
import '../relay_http_query_client.dart';
import '../relay_provider.dart';
import '../relay_session.dart' show relaySessionProvider;
import '../relay_session_types.dart' show SessionStatus;
import 'activity_api.dart';
import 'activity_carryover.dart';
import 'activity_client.dart';
import 'activity_heal.dart';
import 'activity_mute_follower.dart';
import 'activity_store.dart';

/// Relay unreads are built in only with `--dart-define=BUZZ_V1_ACTIVITY=true`.
///
/// Off by default because the relay starts a person's unread tracking at
/// their first list read and counts nothing older as unread: a background
/// read before any screen shows relay unreads would hide what is unread on
/// NIP-RS today when a later build switches over.
class BuzzV1ActivitySwitch {
  static const _built = bool.fromEnvironment('BUZZ_V1_ACTIVITY');

  @visibleForTesting
  static bool? debugEnabledOverride;

  static bool get enabled => debugEnabledOverride ?? _built;
}

/// Whether the relay at [origin] advertises `buzz_v1` version 2 in its
/// NIP-11 document. Throws when the document can't be read.
typedef BuzzV1Discovery = Future<bool> Function(Uri origin);

/// Read as the relay session reads NIP-11 for its snapshot: through the
/// hosted relay client, which adds sign-in headers only for a relay that
/// requires them.
final buzzV1DiscoveryProvider = Provider<BuzzV1Discovery>(
  (ref) => (origin) async {
    final client = ref.read(hostedHttpClientFactoryProvider)();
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
      discover: () => ref.read(buzzV1DiscoveryProvider)(origin),
      connect: (onRefused) {
        final client = BuzzV1Client(
          relayOrigin: origin,
          nsec: nsec,
          pubkey: pubkey,
          http: RelayHttpQueryClient(
            client: ref.read(hostedHttpClientFactoryProvider)(),
          ),
        );
        final store = ActivityStore(
          read: client.activity,
          write: client.readState,
          gates: [settled],
          onRefused: onRefused,
          storage: PrefsActivityStorage(
            ref.read(savedPrefsProvider),
            activityStorageKey(pubkey, config.baseUrl),
          ),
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

    // Foreground, not every `resumed`: Control Center, a system alert or the
    // app switcher pass through `inactive` without leaving the app.
    ref.listen(appForegroundProvider, (was, foreground) {
      if (foreground && was == false) unawaited(binding.sync());
    });
    var hadConnected =
        ref.read(relaySessionProvider).status == SessionStatus.connected;
    ref.listen(
      relaySessionProvider.select(
        (session) => session.status == SessionStatus.connected,
      ),
      (was, connected) {
        if (!connected || was == true) return;
        hadConnected ? binding.reconnected() : binding.connected();
        hadConnected = true;
      },
    );
    Future.microtask(binding.sync);
    return null;
  }

  /// Brings the list up to date now: a `since` read, or page one. Shares a
  /// read already running. Does nothing while relay unreads are off.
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

  /// The relay doesn't advertise `buzz_v1` version 2: nothing to read until
  /// it reconnects or the provider rebuilds.
  bool _absent = false;
  bool _closed = false;
  Timer? _jitter;
  Timer? _rediscover;
  int _discoveryFailures = 0;

  /// Discovers once. A failed discovery runs again after about 5 s,
  /// doubling to about 5 min, or sooner on the next trigger.
  Future<ActivityStore?> _open() => _opening ??= () async {
    final bool advertised;
    try {
      advertised = await discover();
    } on Object catch (error) {
      debugPrint('buzz_v1 discovery failed: $error');
      _opening = null;
      _retryDiscovery();
      return null;
    }
    _rediscover?.cancel();
    _discoveryFailures = 0;
    if (_closed) return null;
    if (!advertised) {
      _absent = true;
      return null;
    }
    final _ActivityParts parts;
    try {
      parts = connect(_refused);
    } on Object catch (error) {
      // Discovery answered; the next trigger builds the store again.
      debugPrint('buzz_v1 activity store failed to open: $error');
      _opening = null;
      return null;
    }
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

  Future<void> sync() async {
    if (_recheck) await _recheckAccess();
    if (_closed || _absent) return;
    final store = _store ?? await _open();
    if (_closed) return;
    await store?.sync();
    stepsTrigger();
  }

  /// A one-time step may be due: the list answered, NIP-RS settled, or the
  /// mutes or channel list changed.
  void stepsTrigger() {
    if (!_closed) unawaited(_parts?.run() ?? Future.value());
  }

  Future<List<IntentOutcome>> send(List<ReadIntent> intents) async {
    final store = _closed || _absent ? null : _store ?? await _open();
    return store?.send(intents) ??
        [for (final _ in intents) IntentOutcome.unknown];
  }

  void _refused() {
    _refusals++;
    _recheck = true;
    unawaited(_recheckAccess());
  }

  /// Discovery again after a refusal. A relay that no longer advertises
  /// `buzz_v1` is dark: the list and its saved copy go, so nothing stale
  /// lingers. One that still does keeps its list, stale, for the next
  /// trigger to read. A discovery that fails waits for the next trigger.
  Future<void> _recheckAccess() async {
    if (_rechecking || _closed) return;
    _rechecking = true;
    try {
      while (_recheck && !_closed) {
        final store = _store;
        final seen = _refusals;
        final advertised = await discover();
        if (_closed) return;
        // A refusal since discovery began may postdate its answer: ask again.
        if (seen != _refusals) continue;
        _recheck = false;
        if (!advertised && identical(_store, store)) _goDark();
      }
    } on Object catch (error) {
      debugPrint('buzz_v1 discovery after a refusal failed: $error');
    } finally {
      _rechecking = false;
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

  void _retryDiscovery() {
    if (_closed) return;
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

  /// The first connection: discovery that failed offline runs now. Once the
  /// store exists, it retries its own failed reads.
  void connected() {
    if (_store == null && _opening == null) unawaited(sync());
  }

  /// Back after a drop. Every client reconnects at once after a relay
  /// restart, so each waits a random 0-10 s first. A restart may also have
  /// turned `buzz_v1` on, so a relay that lacked it is asked again.
  void reconnected() {
    if (_absent) {
      _absent = false;
      _opening = null;
    }
    _jitter?.cancel();
    _jitter = Timer(
      Duration(milliseconds: random.nextInt(10001)),
      () => unawaited(sync()),
    );
  }

  void dispose() {
    _closed = true;
    _jitter?.cancel();
    _rediscover?.cancel();
    _parts?.dispose();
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
  /// mark unread on the scope. An Inbox mark saved before scopes existed
  /// names none, so it can't be matched to a row. An Inbox entry counts as
  /// in force whenever it exists: stale ones are pruned only while the inbox
  /// provider is watched, so this errs toward not healing.
  @override
  bool marked(String channelId, String? rootId) {
    final readState = _ref.read(readStateProvider.notifier);
    if (readState.hasHandMarkedUnread(channelId, threadRootId: rootId)) {
      return true;
    }
    final scope = rootId == null ? channelId : threadContextKey(rootId);
    return _ref.read(inboxLocalStateProvider).unreadScopes.containsValue(scope);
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
