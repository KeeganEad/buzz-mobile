import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../features/age_gate/age_signal_provider.dart';
import '../../../features/channels/channel.dart';
import '../../../features/channels/channel_mutes/channel_mutes_provider.dart';
import '../../../features/channels/channel_unread.dart';
import '../../../features/channels/channels_provider.dart';
import '../../community/community.dart';
import '../../community/community_provider.dart';
import '../../hosted/builderlab_account.dart' show AccountFailure;
import '../../hosted/hosted_relay_auth.dart'
    show hostedHttpClientFactoryProvider;
import '../../read_state/read_state_provider.dart';
import '../../read_state/thread_follows_format.dart';
import '../app_lifecycle_provider.dart';
import '../media_disk_cache.dart' show mediaCacheRootProvider;
import '../nip11_document.dart';
import '../nostr_models.dart' show EventKind, NostrFilter;
import '../relay_http_query_client.dart';
import '../relay_provider.dart';
import '../relay_session.dart' show relaySessionProvider;
import '../relay_session_types.dart'
    show RelaySubscriptionStatus, SessionStatus;
import '../../theme/theme_provider.dart' show savedPrefsProvider;
import 'activity_api.dart';
import 'activity_carryover.dart';
import 'activity_client.dart';
import 'activity_flags.dart';
import 'activity_follows.dart';
import 'activity_mute_edits.dart';
import 'activity_switch.dart';
import 'activity_signals.dart';
import 'activity_store.dart';
// Release scripts match this import to decide whether to enable phone sync.
import 'activity_thread_carry.dart';

export 'activity_switch.dart';

part 'activity_mute_target.dart';
part 'activity_transfer.dart';

/// What a relay's NIP-11 document offers: `buzz_v1` version 2,
/// `buzz-v1-follow-sync`, and who signs the read-state signal (null when none).
typedef BuzzV1Support = ({
  bool activity,
  bool carryState,
  bool followSync,
  String? signalAuthor,
});

/// What the relay at [origin] offers, from its NIP-11 document. Throws when the document can't be read: a
/// [Nip11StatusException] when the relay answered with another status.
/// [canSend], checked as the request goes out, holds back one still waiting
/// for its sign-in headers once it says no.
typedef BuzzV1Discovery =
    Future<BuzzV1Support> Function(Uri origin, {bool Function()? canSend});

/// Read as the relay session reads NIP-11 for its snapshot: through the
/// hosted relay client, which adds sign-in headers only for a relay that
/// requires them.
final buzzV1DiscoveryProvider = Provider<BuzzV1Discovery>(
  (ref) => (origin, {canSend}) async {
    final client = ref.read(hostedHttpClientFactoryProvider)(canSend: canSend);
    try {
      final info = (await fetchNip11Document(
        client,
        origin.replace(path: '/'),
        followRedirects: false,
      )).document;
      return (
        activity: buzzV1Advertised(info),
        carryState: carryStateAdvertised(info),
        followSync: followSyncAdvertised(info),
        signalAuthor: buzzV1SignalAuthor(info),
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

/// The relay's own copy of the person's thread follows, by thread key; empty
/// until [buzzV1ActivityProvider] has read it. Read state then shows the
/// newest choice of each thread, from this or the synced NIP-RS ones.
final relayThreadFollowsProvider =
    NotifierProvider<RelayThreadFollows, RelayFollows>(RelayThreadFollows.new);

class RelayThreadFollows extends Notifier<RelayFollows> {
  /// Another identity or community starts empty.
  @override
  RelayFollows build() {
    ref.watch(relayConfigProvider);
    return const {};
  }

  void set(RelayFollows follows) => state = follows;
}

/// The channels the person is in, and whether each is a DM; null until the
/// channel list has loaded. The list changes with every message; this
/// notifies only when these do.
final memberChannelsProvider =
    NotifierProvider.autoDispose<MemberChannels, Map<String, bool>?>(
      MemberChannels.new,
    );

class MemberChannels extends Notifier<Map<String, bool>?> {
  @override
  Map<String, bool>? build() {
    ref.listen(channelsProvider, (_, next) {
      final channels =
          ref.read(channelsProvider.notifier).hasConfirmedMembership
          ? next.value
          : null;
      if (channels == null) {
        if (state != null) state = null;
        return;
      }
      if (_sameMembership(state, channels)) return;
      state = _buildMap(channels);
    });
    final channels = ref.read(channelsProvider).value;
    return channels == null ||
            !ref.read(channelsProvider.notifier).hasConfirmedMembership
        ? null
        : _buildMap(channels);
  }

  static Map<String, bool> _buildMap(List<Channel> channels) => {
    for (final channel in channels)
      if (channel.isMember) channel.id: channel.isDm,
  };

  static bool _sameMembership(
    Map<String, bool>? current,
    List<Channel> channels,
  ) {
    if (current == null) return false;
    var count = 0;
    for (final channel in channels) {
      if (!channel.isMember) continue;
      if (current[channel.id] != channel.isDm) return false;
      count++;
    }
    return count == current.length;
  }
}

/// The list's relay unreads for the active community, or null while they
/// are off: not built in, no signing key, the relay doesn't advertise them,
/// or discovery hasn't answered yet. Home starts sync for carryover and
/// direct reads, plus follows when supported. Badges stay local.
final buzzV1ActivityProvider =
    NotifierProvider<BuzzV1ActivityNotifier, ActivityState?>(
      BuzzV1ActivityNotifier.new,
    );

/// Start the transfer without subscribing Home to relay badges.
void watchRelayActivity(WidgetRef ref) {
  if (BuzzV1ActivitySwitch.enabled && ref.watch(nipRsSettledProvider)) {
    ref.watch(buzzV1ActivityProvider.notifier);
  }
}

class BuzzV1ActivityNotifier extends Notifier<ActivityState?> {
  _ActivityBinding? _binding;
  ActivityMuteEdits? _edits;

  bool get _accepting =>
      _binding?._absent == false && _binding?._store?.flagsKnown != false;

  bool get _acceptingReads =>
      _accepting &&
      (!_binding!._readsAbsent ||
          ref.read(relaySessionProvider).status == SessionStatus.connected);

  void recordMarks(List<ReadIntent> marks) {
    if (_acceptingReads) _edits?.recordMarks(marks);
  }

  void recordAutomaticMarks(List<ReadIntent> marks) {
    if (_acceptingReads) _edits?.recordAutomaticMarks(marks);
  }

  Future<void> flushMarks() async {
    await _edits?.firstSaved();
  }

  // A community switch rebuilds the binding, but the notifier survives.
  // Discovery alone cannot restore access to this account's cached rows.
  final _refusedLists = <String>{};

  @override
  ActivityState? build() {
    _binding = null;
    _edits = null;
    if (!BuzzV1ActivitySwitch.enabled) return null;
    // Close the old binding immediately, even when Home stops listening.
    if (ref.watch(ageSignalProvider) == AgeSignalState.restricted) return null;
    final config = ref.watch(relayConfigProvider);
    final target = ref.watch(activityMuteTargetProvider);
    if (target == null) return null;
    if (!ref.watch(communityListProvider.select(target._member))) return null;
    final nsec = config.nsec!;
    final pubkey = target._pubkey;
    final origin = target._origin;
    final key = target._key;
    final edits = target._edits;
    bool retained() =>
        ref.mounted && target._member(ref.read(communityListProvider));
    _edits = edits;
    final random = ref.read(buzzV1RandomProvider);
    final carrySource = ref.read(buzzV1CarrySourceProvider);
    final settled = ValueNotifier(ref.read(nipRsSettledProvider));
    ref.onDispose(settled.dispose);
    late final _ActivityBinding binding;
    binding = _ActivityBinding(
      random: random,
      resolveDiscovery: edits.resolveDiscovery,
      hasMembership: () => ref.read(memberChannelsProvider) != null,
      settled: () =>
          retained() &&
          ref.read(nipRsSettledProvider) &&
          ref.read(appForegroundProvider) &&
          ref.read(relaySessionProvider).status == SessionStatus.connected,
      // A discovery waiting on sign-in when the app leaves isn't sent.
      discover: () => ref.read(buzzV1DiscoveryProvider)(
        origin,
        canSend: () => binding.sending && retained(),
      ),
      connect: () {
        late final ActivityStore store;
        final client = BuzzV1Client(
          relayOrigin: origin,
          nsec: nsec,
          pubkey: pubkey,
          http: RelayHttpQueryClient(
            // A request waiting on sign-in when the app leaves isn't sent.
            client: ref.read(hostedHttpClientFactoryProvider)(
              canSend: () => store.canSend && retained(),
              canPost: () =>
                  identical(binding._store, store) && binding.canPost,
            ),
          ),
        );
        store = ActivityStore(
          flags: ref.read(buzzV1ActivityFlagsProvider)(key),
          muteEdits: edits,
          read: client.activity,
          onRead: binding.listRead,
          onReadIdle: binding._readFollows,
          onRefused: binding.refused,
          storage: ref.read(buzzV1ActivityStorageProvider)(key),
          random: random,
        );
        final changes = store.carried || !store.flagsKnown
            ? null
            : ref.listen(
                buzzV1CarryChangesProvider,
                (_, _) => binding.carryTrigger(),
              );
        binding._carry = ActivityCarryover(
          store: store,
          source: carrySource,
          send: (batch) => binding.transfer(batch, refresh: false),
          canTransfer: () => binding.canTransfer,
          onCompleted: changes?.close,
          settled: settled,
          random: random,
        );
        binding._closeChanges = changes?.close;
        return (store: store, client: client);
      },
      connectFollows: (store) {
        final followClient = BuzzV1Client(
          relayOrigin: origin,
          nsec: nsec,
          pubkey: pubkey,
          http: RelayHttpQueryClient(
            // Follow writes are not gated by unread transfer eligibility,
            // but stop when the activity list is refused or rate-limited.
            client: ref.read(hostedHttpClientFactoryProvider)(
              canSend: () => !binding._hidden && store.canSend && retained(),
            ),
          ),
        );
        late final RelayFollowSync follows;
        follows = RelayFollowSync(
          read: followClient.follows,
          write: (batch) => binding._signals.write(
            batch,
            store,
            followClient.readState,
            () =>
                binding._signalAuthor != null &&
                !binding._closed &&
                identical(binding._follows, follows),
          ),
          entries: () => ref.mounted
              ? ref
                    .read(readStateProvider.notifier)
                    .followsToSend(pubkey, config.baseUrl)
              : null,
          channels: () =>
              (ref.mounted ? ref.read(memberChannelsProvider) : null) ??
              const {},
          publish: (next) {
            if (ref.mounted && _binding == binding) {
              ref.read(relayThreadFollowsProvider.notifier).set(next);
            }
          },
          onWait: store.requestFailed,
          onMissing: binding._followMissing,
          waitUntil: () => store.blockedUntil,
          random: random,
        );
        final subscriptions = <ProviderSubscription<Object?>>[];
        if (ref.mounted) {
          // Only listen once discovery confirms the relay supports follow sync.
          subscriptions.add(
            ref.listen<int>(
              savedThreadFollowsSignalProvider,
              (_, _) => unawaited(follows.check()),
            ),
          );
          subscriptions.add(
            ref.listen<Map<String, bool>?>(memberChannelsProvider, (was, next) {
              if (next == null) return;
              if (was == null) {
                follows.listed();
                unawaited(binding._readFollows());
                return;
              }
              if (next.keys.any((id) => !was.containsKey(id))) {
                follows.joined();
              }
            }),
          );
        }
        return (
          follows: follows,
          closeFollows: () {
            for (final subscription in subscriptions) {
              subscription.close();
            }
            followClient.close();
            if (ref.mounted && _binding == binding && !binding._closed) {
              ref.read(relayThreadFollowsProvider.notifier).set(const {});
            }
          },
        );
      },
      followSignal:
          ({
            required author,
            required onSignal,
            required onReady,
            required onClosed,
          }) => ref
              .read(relaySessionProvider.notifier)
              .subscribeLive(
                NostrFilter(
                  kinds: const [EventKind.readStateSignal],
                  tags: {
                    '#p': [pubkey],
                  },
                  limit: 0,
                ),
                // A relay that lets anyone publish this kind could pass on a
                // forged one, and each signal costs a read.
                (event) {
                  if (event.kind == EventKind.readStateSignal &&
                      event.pubkey == author &&
                      event.tags.any(
                        (tag) =>
                            tag.length > 1 && tag[0] == 'p' && tag[1] == pubkey,
                      )) {
                    onSignal(event.content);
                  }
                },
                onClosed: (_) => onClosed(),
                onStatusChanged: (status) {
                  if (status == RelaySubscriptionStatus.ready) onReady();
                },
                resumeSince: false,
              ),
      signalOwner: () =>
          ref.read(relaySessionProvider.notifier).liveSubscriptionOwner,
      onState: (next) {
        if (_binding == binding) state = next;
      },
    );
    binding._hidden = _refusedLists.remove(key);
    ref.onDispose(() {
      if (binding._hidden) _refusedLists.add(key);
    });
    _binding = binding;
    target._binding = binding;
    ref.onDispose(() {
      if (identical(target._binding, binding)) target._binding = null;
    });
    if (carrySource is _DeviceCarrySource) {
      final history = carrySource._history;
      history.onRecovered = binding.evidenceChanged;
      ref.onDispose(() => history.onRecovered = null);
      ref.onDispose(history.resetRootWait);
      ref.onDispose(carrySource._inbox.reset);
    }
    ref.onDispose(binding.dispose);
    ref.listen(nipRsSettledProvider, (_, ready) {
      settled.value = ready;
      if (ready) binding.carryTrigger();
    });

    bool connectedNow() =>
        ref.read(relaySessionProvider).status == SessionStatus.connected;
    if (!ref.read(appForegroundProvider)) {
      binding.backgrounded(connected: connectedNow());
    }
    var connections = 0;
    // Foreground, not every `resumed`: Control Center, a system alert or the
    // app switcher pass through `inactive` without leaving the app.
    ref.listen(appForegroundProvider, (was, foreground) {
      if (!foreground) return binding.backgrounded(connected: connectedNow());
      if (was != false) return;
      binding.resuming();
      binding.evidenceChanged();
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
        if (!connected) {
          binding.disconnected();
          return;
        }
        if (was == true) return;
        connections++;
        binding.invalidateSupport();
        final reconnect = hadConnected;
        hadConnected = true;
        // The session replays its live streams right after it says it is
        // connected: one added before that would be sent twice.
        scheduleMicrotask(() {
          if (!ref.mounted || !connectedNow()) return;
          unawaited(binding.follow());
          reconnect ? binding.reconnected() : binding.connected();
        });
      },
    );
    Future.microtask(binding.start);
    return null;
  }

  /// Brings the list up to date now: a `since` read, or page one. Shares a
  /// read already running. Does nothing while relay unreads are off or the
  /// app is in the background.
  Future<void> syncActivity() => _binding?.sync() ?? Future.value();

  /// One migration batch at a time. The caller owns the durable plan.
  Future<List<IntentOutcome>> transferUnreads(List<ReadIntent> batch) {
    if (batch.length > activityMaxIntents ||
        batch.any((intent) => intent.type != ReadIntentType.carryUnread)) {
      throw ArgumentError(
        'Expected at most $activityMaxIntents unread transfers',
      );
    }
    if (batch.isEmpty) return Future.value([]);
    return _binding?.transfer(batch) ??
        Future.value(List.filled(batch.length, IntentOutcome.unknown));
  }
}

typedef _Connection = ({ActivityStore store, BuzzV1Client client});
typedef _FollowConnection = ({
  RelayFollowSync follows,
  void Function() closeFollows,
});

/// How long a startup or resume-reconnect read waits for the signal REQ's EOSE
/// when cached rows are already shown, before reading anyway.
const _signalReadyFallback = Duration(seconds: 1);

/// Discovery, the store and the triggers for one person on one relay.
class _ActivityBinding {
  _ActivityBinding({
    required this.random,
    required this.discover,
    required this.resolveDiscovery,
    required this.settled,
    required this.hasMembership,
    required this.connect,
    required this.connectFollows,
    required this.followSignal,
    required this.signalOwner,
    required this.onState,
  });

  final bool Function() settled;
  final bool Function() hasMembership;
  final Future<BuzzV1Support> Function() discover;
  final void Function(bool) resolveDiscovery;
  bool _checkingSupport = true;
  int _discoveryGeneration = 0;
  final _Connection Function() connect;
  final _FollowConnection Function(ActivityStore) connectFollows;

  /// Follows the read-state signal, reconnects included, until the session
  /// changes [signalOwner]. Registers immediately so `cancel` can detach
  /// before `ready` settles; `onReady` runs each time the relay has the REQ,
  /// `onClosed` when the relay ends it for good.
  final ({Future<void> ready, void Function() cancel}) Function({
    required String author,
    required void Function(String content) onSignal,
    required void Function() onReady,
    required void Function() onClosed,
  })
  followSignal;
  final Object Function() signalOwner;
  final void Function(ActivityState?) onState;
  final math.Random random;

  ActivityStore? _store;
  BuzzV1Client? _client;
  RelayFollowSync? _follows;
  void Function()? _closeFollows;
  void Function()? _closeClient;
  Future<ActivityStore?>? _opening;

  /// The relay doesn't advertise `buzz_v1` version 2, or refused its NIP-11
  /// document for good: nothing to read until it reconnects or the provider
  /// rebuilds.
  bool _absent = false;
  // While offline, keep the last negative answer for reads.
  bool _readsAbsent = false;

  /// The app came back to the foreground and hasn't read since: the next
  /// connection, or the session found still connected, reads once.
  bool _resuming = false;

  /// In the background a connection reads nothing; the next resume does.
  bool _background = false;
  bool _closed = false;

  bool _followsDue = false;

  /// Whether a request may go out now: in the foreground, not closed.
  bool get sending => !_background && !_closed;
  Timer? _jitter;
  Timer? _readyFallback;
  late final _signals = ActivitySignals(
    delay: () => Duration(milliseconds: random.nextInt(2001)),
    reads: () => _store?.readsStarted ?? 0,
    // A reset or an omitted range cannot prove that follows are current.
    refresh: () => unawaited(sync()),
  );
  String? _signalAuthor;
  Object? _followedOwner;
  void Function()? _unfollow;
  int _followGeneration = 0;
  bool _signalReadyOnConnection = false;
  Timer? _rediscover;
  int _discoveryFailures = 0;

  /// Discovers once per connection. A transient discovery failure
  /// retries after about 5 s, doubling to about 5 min, or sooner
  /// on the next trigger. A relay with no NIP-11 document (404, 410) counts
  /// as not offering `buzz_v1`; any other refusal, or an account signed out
  /// or denied, waits for the next trigger.
  Future<ActivityStore?> _open() => _opening ??= () async {
    final generation = ++_discoveryGeneration;
    _checkingSupport = true;
    final BuzzV1Support support;
    try {
      support = await discover();
    } on Object catch (error) {
      if (_closed || generation != _discoveryGeneration) return null;
      debugPrint('buzz_v1 discovery failed: $error');
      _opening = null;
      switch (error) {
        case Nip11StatusException(statusCode: 404 || 410):
          _waitForTrigger();
          _readsAbsent = _absent = true;
          resolveDiscovery(false);
          _retireFollows();
          _signalAuthor = null;
          _unfollowSignal();
        case Nip11StatusException(:final statusCode)
            when statusCode != 408 && statusCode != 429 && statusCode < 500:
          _waitForTrigger();
        case AccountFailure() when error != AccountFailure.unavailable:
          _waitForTrigger();
        case FormatException():
          // A document that isn't NIP-11 JSON won't fix itself.
          _waitForTrigger();
        default:
          _retryDiscovery();
      }
      return null;
    }
    if (_closed || generation != _discoveryGeneration) return null;
    _waitForTrigger();
    _checkingSupport = false;
    _readsAbsent = _absent = !support.activity;
    resolveDiscovery(support.activity);
    if (!support.activity) {
      _retireFollows();
      _signalAuthor = null;
      _unfollowSignal();
      return null;
    }
    if (_store != null) {
      _carry?.carryStateAdvertised = support.carryState;
      if (!support.followSync) {
        _retireFollows();
      } else if (_follows == null) {
        _attachFollows(_store!);
      }
      final previous = _signalAuthor;
      _signalAuthor = support.signalAuthor;
      if (_signalAuthor == null) {
        _unfollowSignal();
      } else {
        if (previous != _signalAuthor) _unfollowSignal();
        if (!_background) unawaited(follow());
      }
      return _store;
    }
    final _Connection opened;
    try {
      opened = connect();
    } on Object catch (error) {
      // Discovery answered; the next trigger builds the store again.
      debugPrint('buzz_v1 activity store failed to open: $error');
      _opening = null;
      return null;
    }
    final (:store, :client) = opened;
    // Opened by a discovery that answered after the app left: it starts no
    // request until the resume, as one opened before would.
    if (_background) store.pause();

    _store = store;
    _client = client;
    _closeClient = client.close;
    _carry?.carryStateAdvertised = support.carryState;
    if (support.followSync) _attachFollows(store);
    void publish() {
      if (!_hidden) onState(store.state);
    }

    store.addListener(publish);
    publish();
    _signalAuthor = support.signalAuthor;
    if (!_background) unawaited(follow());
    return store;
  }();

  ActivityCarryover? _carry;
  VoidCallback? _closeChanges;
  void carryTrigger() {
    if (sending) unawaited(_carry?.run());
  }

  void evidenceChanged() {
    if (sending) _carry?.evidenceChanged();
  }

  void _closePlan() {
    _closeChanges?.call();
    _closeChanges = null;
    _carry?.dispose();
    _carry = null;
  }

  bool _hidden = false;
  bool _fresh = false;
  int? _postingGeneration;
  bool _retriedMissingRoute = false;

  void _attachFollows(ActivityStore store) {
    try {
      final (:follows, :closeFollows) = connectFollows(store);
      if (_background || _hidden) follows.pause();
      _follows = follows;
      _closeFollows = closeFollows;
      _followsDue = true;
    } on Object catch (error) {
      debugPrint('buzz_v1 follow client failed to open: ${error.runtimeType}');
    }
  }

  // Check discovery once without retrying the missing route in a loop.
  void _followMissing() {
    if (!sending || _absent || _hidden) return;
    _opening = null;
    unawaited(_open());
  }

  void _retireFollows() {
    _follows?.dispose();
    _follows = null;
    _closeFollows?.call();
    _closeFollows = null;
  }

  void listRead() {
    _retriedMissingRoute = false;
    _fresh = true;
    // Any Activity read can consume a signal. Only a covered unchanged
    // range lets the follow client safely skip its own request.
    _followsDue = true;
    if (_hidden) {
      _hidden = false;
      onState(_store!.state);
      if (!_background) {
        _follows?.unpause();
      }
    }
    carryTrigger();
  }

  void refused(int status) {
    _hidden = true;
    _fresh = false;
    _follows?.pause();
    onState(null);
    if (status == 404 || status == 410) {
      _opening = null;
      // Try one read after rediscovery. If the relay advertises a missing
      // route again, leave discovery to the next external trigger.
      if (sending && !_retriedMissingRoute) {
        _retriedMissingRoute = true;
        unawaited(sync());
      }
    }
  }

  /// Asks for the signal where the relay lists it. Called on each connection
  /// and on resume when detached in the background; it asks again only after
  /// the relay ended the REQ, after background detach, or after a session
  /// rebuild, which drops the REQ without a CLOSED.
  Future<void> follow() async {
    if (_closed || _background) return;
    final author = _signalAuthor;
    final owner = signalOwner();
    if (author == null || _followedOwner == owner) return;
    final generation = ++_followGeneration;
    _followedOwner = owner;
    _signalReadyOnConnection = false;
    void ended() {
      if (_followGeneration != generation) return;
      if (_followedOwner == owner) {
        _followedOwner = null;
        _unfollow = null;
        _signalReadyOnConnection = false;
      }
      _flushReadyFallback();
    }

    final ({Future<void> ready, void Function() cancel}) handle;
    try {
      handle = followSignal(
        author: author,
        onSignal: (content) {
          if (_followGeneration == generation && sending) {
            _signals.receive(content);
          }
        },
        onReady: () {
          if (_followGeneration == generation) _onSignalReady();
        },
        onClosed: ended,
      );
    } on Object catch (error) {
      ended();
      debugPrint('buzz_v1 read-state signal failed: $error');
      return;
    }
    if (_closed || _followGeneration != generation || _followedOwner != owner) {
      handle.cancel();
      return;
    }
    _unfollow = handle.cancel;
    try {
      await handle.ready;
      if (_closed || _followGeneration != generation) {
        handle.cancel();
      }
    } on Object catch (error) {
      // The other triggers keep the list current until the next connection.
      ended();
      debugPrint('buzz_v1 read-state signal failed: $error');
    }
  }

  void _unfollowSignal() {
    _followGeneration++;
    _signalReadyOnConnection = false;
    final unfollow = _unfollow;
    _unfollow = null;
    _followedOwner = null;
    unfollow?.call();
  }

  void _onSignalReady() {
    if (_closed) return;
    _signalReadyOnConnection = true;
    if (_background) return;
    final fallback = _readyFallback;
    if (fallback != null) {
      fallback.cancel();
      _readyFallback = null;
      _jitter?.cancel();
      unawaited(sync());
      return;
    }
    _readAfterJitter();
  }

  void _armReadyFallback() {
    if (_closed || _background) return;
    _readyFallback?.cancel();
    final started = _store?.readsStarted ?? 0;
    _readyFallback = Timer(_signalReadyFallback, () {
      _readyFallback = null;
      if (_closed || _background) return;
      unawaited(_catchUp(started));
    });
  }

  void _flushReadyFallback() {
    final fallback = _readyFallback;
    if (fallback == null) return;
    fallback.cancel();
    _readyFallback = null;
    if (_closed || _background) return;
    unawaited(sync());
  }

  /// The first read, unless the app started in the background: then the
  /// first resume reads.
  void start() {
    if (!_background) unawaited(_readOnReadyOrNow());
  }

  /// Shows cached rows right away and, when a saved list is present and a
  /// signal REQ is awaiting its EOSE, combines the network read with EOSE
  /// (falling back after [_signalReadyFallback]). When empty, reads page one
  /// right away.
  Future<void> _readOnReadyOrNow() async {
    if (_closed || _absent || _background) return;
    final store = await _open();
    if (store == null || _closed || _background) return;
    await store.loaded;
    if (_closed || _background) return;
    if (!_hidden &&
        store.hasMarker &&
        _signalAuthor != null &&
        !_signalReadyOnConnection &&
        _followedOwner != null) {
      _armReadyFallback();
      return;
    }
    await store.sync();
  }

  /// One read, unless the app is in the background: checked again once
  /// discovery answers, and the store checks before each request.
  Future<void> sync() async {
    if (_closed || _absent || _background) return;
    final store = await _open();
    if (_closed || _background || store == null) return;
    await store.sync();
  }

  /// After the list, whose first read starts the account on the relay. When
  /// that read failed, the store's own retry gets here.
  Future<void> _readFollows() async {
    if (!_followsDue ||
        !_fresh ||
        _follows == null ||
        !hasMembership() ||
        _hidden ||
        _store?.readyForFollows != true) {
      return;
    }
    _followsDue = false;
    await _follows?.sync(force: true, unchanged: _store?.unchangedFollows);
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
      () => unawaited(_readOnReadyOrNow()),
    );
  }

  /// The first connection: discovery that failed offline runs now, as does
  /// the read of a resume that waited for it. Once the store exists, it
  /// retries its own failed reads.
  void connected() {
    if (_background) return;
    if (_resuming || _checkingSupport) {
      _resuming = false;
      unawaited(_readOnReadyOrNow());
    }
  }

  /// The session dropped. Detach in the background so a background reconnect
  /// (such as a notification reply) does not replay a signal REQ against the
  /// send quota.
  void disconnected() {
    invalidateSupport();
    _signalReadyOnConnection = false;
    if (_background) _unfollowSignal();
  }

  // Retire both answers and requests before a tap or queued write can
  // observe another connection's capabilities.
  void invalidateSupport() {
    _discoveryGeneration++;
    _checkingSupport = true;
    _absent = false;
    _opening = null;
    _rediscover?.cancel();
    _carry?.carryStateAdvertised = false;
  }

  // An Activity retry can cover a list read, never discovery. If it
  // already ran, just finish checking support and wake the writer.
  Future<void> _catchUp(int? started) async {
    if (_closed || _background || _absent) return;
    if (_store?.readsStarted == started) return sync();
    if (_checkingSupport) await _resumeQueue();
  }

  /// Back after a drop. Every client reconnects at once after a relay
  /// restart, so each waits a random 0-10 s first; a resume reads at once
  /// (combined at EOSE when cached rows are already shown), since only this
  /// app came back. A restart may also have turned `buzz_v1` on, so a relay
  /// that lacked it is asked again.
  void reconnected() {
    _jitter?.cancel();
    if (_background) return;
    if (_resuming) {
      _resuming = false;
      unawaited(_readOnReadyOrNow());
      return;
    }
    // Resume an existing queue as soon as support is confirmed. Keep
    // the ordinary catch-up read spread across reconnecting clients.
    if (_store?.carried == false || _store?.muteEdits?.hasWork == true) {
      unawaited(_resumeQueue());
    }
    if (_readyFallback != null) return;
    _readAfterJitter();
  }

  Future<void> _resumeQueue() async {
    if (await _open() != null) carryTrigger();
  }

  /// One read after a random 0-10 s, unless another starts first. Asked
  /// again once the relay has the signal REQ, so no change falls between.
  void _readAfterJitter() {
    if (_closed || _background) return;
    _jitter?.cancel();
    final started = _store?.readsStarted;
    _jitter = Timer(Duration(milliseconds: random.nextInt(10001)), () {
      unawaited(_catchUp(started));
    });
  }

  /// Back in the foreground: one read, by [resumedConnected] or the next
  /// connection, whichever comes first.
  void resuming() {
    _background = false;
    _resuming = true;
    _store?.unpause();
    if (!_hidden) _follows?.unpause();
  }

  /// The session was still connected after a resume: restore the signal
  /// subscription if it was skipped or detached in the background, and read
  /// once unless a connection already did.
  void resumedConnected() {
    if (!_resuming) return;
    _resuming = false;
    if (_signalAuthor != null && _followedOwner != signalOwner()) {
      unawaited(follow());
    }
    unawaited(_readOnReadyOrNow());
  }

  /// In the background no trigger reads: a reconnect wait, discovery retry
  /// or store retry still running is dropped, a read or discovery in flight
  /// starts no further request, a connection made meanwhile reads nothing,
  /// and the next resume reads instead.
  void backgrounded({required bool connected}) {
    _background = true;
    _resuming = false;
    _jitter?.cancel();
    _readyFallback?.cancel();
    _readyFallback = null;
    _signals.clear();
    _rediscover?.cancel();
    _store?.pause();
    _follows?.pause();
    if (!connected) _unfollowSignal();
  }

  void dispose() {
    _closed = true;
    _unfollowSignal();
    _jitter?.cancel();
    _readyFallback?.cancel();
    _readyFallback = null;
    _signals.clear();
    _rediscover?.cancel();
    _closePlan();
    _store?.dispose();
    _retireFollows();
    _closeClient?.call();
  }
}

/// What the carryover reads of this device.
final buzzV1CarrySourceProvider = Provider<CarryoverSource>(
  _DeviceCarrySource.new,
);

/// Changes whenever what [buzzV1CarrySourceProvider] shows may have: the
/// mutes or the channel list. The unread history settling notifies
/// nothing; the carryover looks again on its own backoff.
final buzzV1CarryChangesProvider = Provider.autoDispose<Object?>(
  (ref) => (
    ref.watch(channelMutesProvider.select((mutes) => mutes.version)),
    ref.watch(channelsProvider),
  ),
);

/// NIP-RS, the channel list and the mutes, read when the carryover asks.
class _DeviceCarrySource implements CarryoverSource {
  _DeviceCarrySource(this._ref);

  final Ref _ref;

  final _history = CarryHistoryReader();
  final _inbox = CarryInboxWait();

  ChannelsNotifier get _channels => _ref.read(channelsProvider.notifier);

  @override
  Set<String>? muted() {
    final mutes = _ref.read(channelMutesProvider);
    return mutes.isReady && mutes.relayLoaded ? mutedChannelIdsOf(mutes) : null;
  }

  @override
  bool get confirmed => _channels.carryRosterReady;

  @override
  bool get evidenceReady =>
      _history.ready(_channels) && _inbox.ready(_ref, _history.onRecovered);

  /// From saved markers alone: no channel list or unread walk.
  @override
  bool get storesNothing =>
      _ref.read(readStateProvider).contexts.isEmpty &&
      _ref.read(readStateProvider.notifier).activeChannelOverrides.isEmpty &&
      !hasInboxOverrides(_ref);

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
    final threads = ThreadCarry(_ref, readState, _inbox);
    final observed = notifier.unreadForDisplayAndMarkRead;
    for (final channel in channels) {
      threads.observe(channel.id, observed[channel.id]);
      threads.observe(channel.id, _history.events(channel.id));
      final extra = recoveredHighlights(
        channel,
        readState,
        _history.events(channel.id),
      );
      if (extra.rowUnread) highlights.rowUnread.add(channel.id);
      if (extra.attention) highlights.attention.add(channel.id);
    }
    final forced = readState.locallyForcedChannelIds;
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
            reopened: threads.reopened.contains(channel.id),
            unreadThreads: threads.roots[channel.id] ?? const {},
          ),
        ...threads.hiddenMentions(hidden),
      ],
    );
  }
}
