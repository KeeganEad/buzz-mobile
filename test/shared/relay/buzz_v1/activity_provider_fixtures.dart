part of 'activity_provider_test.dart';

http.Response _delta(int after, int next, {required bool changed}) =>
    http.Response(
      jsonEncode({
        'rows': [],
        'removed': [],
        'marker': '$next.0',
        'reset': false,
        'follow_changes': {'after': after, 'next': next, 'changed': changed},
      }),
      200,
    );

/// One saved list per key that outlives each store, as the file does.
class _SharedStorage implements ActivityStorage {
  _SharedStorage(this._saved, this._key);

  final Map<String, SavedActivity> _saved;
  final String _key;
  bool _closed = false;

  @override
  Future<SavedActivity?> load() async => _closed ? null : _saved[_key];

  @override
  void save(SavedActivity saved, {ActivityChanges? changes}) {
    if (!_closed) _saved[_key] = saved;
  }

  @override
  void clear() {
    if (!_closed) _saved.remove(_key);
  }

  @override
  void close() => _closed = true;
}

class _Lifecycle extends AppLifecycleNotifier {
  AppLifecycleState initial = AppLifecycleState.resumed;

  @override
  AppLifecycleState build() => initial;

  void set(AppLifecycleState next) => state = next;
}

final memberOf = StateProvider<Map<String, bool>?>(
  (ref) => const {'a5f83450-f4a9-41a6-8190-73d99d534a8e': false},
);

class _MemberChannels extends MemberChannels {
  @override
  Map<String, bool>? build() => ref.watch(memberOf);
}

class _Channels extends ChannelsNotifier {
  @override
  bool get hasConfirmedMembership => true;

  @override
  Future<List<Channel>> build() async => const [];

  void set(List<Channel> channels) => state = AsyncData(channels);
}

/// Read state holding only synced follow choices.
class _Follows extends ReadStateNotifier {
  Map<String, ThreadFollowChoice>? _synced = const {};

  @override
  ReadStateState build() => const ReadStateState.inert();

  @override
  SyncedFollows? followsToSend(String pubkey, String relayUrl) =>
      switch (_synced) {
        final synced? => (all: synced, own: synced),
        null => null,
      };

  void choose(Map<String, ThreadFollowChoice> synced, {bool saving = false}) {
    if (saving) return;
    _synced = synced;
    ref.read(savedThreadFollowsSignalProvider.notifier).notify();
  }
}

class _Session extends RelaySessionNotifier {
  SessionStatus status = SessionStatus.connected;

  @override
  SessionState build() => SessionState(status: status);

  void set(SessionStatus next) => state = SessionState(status: next);

  /// The live streams asked for, each with its handlers.
  final follows =
      <
        ({
          NostrFilter filter,
          void Function(NostrEvent) onEvent,
          void Function(RelaySubscriptionStatus) onStatus,
        })
      >[];
  int unfollowed = 0;

  /// A rebuild replaces it and drops every live stream.
  Object owner = Object();

  @override
  Object get liveSubscriptionOwner => owner;

  void signal({String? author}) => follows.last.onEvent(
    NostrEvent(
      id: hex('1'),
      pubkey: author ?? hex('2'),
      createdAt: 1,
      kind: 24260,
      tags: [
        ['p', _keys.public],
      ],
      content: 'nonce',
      sig: '',
    ),
  );

  /// When set, the next [subscribeLive] keeps `ready` pending until completed.
  Completer<void>? holdFollow;

  @override
  ({Future<void> ready, void Function() cancel}) subscribeLive(
    NostrFilter filter,
    void Function(NostrEvent) onEvent, {
    void Function(String message)? onClosed,
    void Function(RelaySubscriptionStatus status)? onStatusChanged,
    bool resumeSince = true,
  }) {
    follows.add((
      filter: filter,
      onEvent: onEvent,
      onStatus: onStatusChanged ?? (_) {},
    ));
    var cancelled = false;
    final held = holdFollow;
    return (
      ready: held?.future ?? Future<void>.value(),
      cancel: () {
        if (cancelled) return;
        cancelled = true;
        unfollowed++;
      },
    );
  }
}

class _Config extends RelayConfigNotifier {
  _Config(this.nsec);

  final String nsec;

  @override
  RelayConfig build() =>
      RelayConfig(baseUrl: 'https://relay.example.org', nsec: nsec);

  void switchTo(String baseUrl, {String? nsec}) =>
      state = RelayConfig(baseUrl: baseUrl, nsec: nsec ?? this.nsec);
}

class _HoldActivityClient extends http.BaseClient {
  _HoldActivityClient(this._inner, this._takeHold);

  final http.Client _inner;
  final Completer<void>? Function() _takeHold;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (request.url.path == '/buzz/v1/me/activity') {
      final hold = _takeHold();
      if (hold != null) await hold.future;
    }
    return _inner.send(request);
  }
}

/// Jitter at its top: the longest reconnect wait.
class _TopRandom implements math.Random {
  @override
  double nextDouble() => 1 - 1e-9;

  @override
  bool nextBool() => true;

  @override
  int nextInt(int max) => max - 1;
}

class _Members extends CommunityListNotifier {
  _Members(this.other);
  final String other;
  @override
  Future<List<Community>> build() => SynchronousFuture([
    for (final host in ['relay', 'other'])
      for (final key in [_keys.nsec, other])
        Community.create(
          name: host,
          relayUrl: 'https://$host.example.org',
          nsec: key,
        ),
  ]);
  void leave() => state = const AsyncData([]);
}

final _settledProvider = NotifierProvider<TestSettled, bool>(TestSettled.new);

/// NIP-RS as settled or not, set by the test.
class TestSettled extends Notifier<bool> {
  @override
  bool build() => false;

  void set(bool next) => state = next;
}

class _DelayedAuth extends HostedRelayAuth {
  _DelayedAuth() : super(BuilderlabAccountClient());
  Completer<void>? hold;
  bool waiting = false;

  @override
  bool protects(RelayConfig config) => true;

  @override
  Future<Map<String, String>> headers(
    RelayConfig config, {
    bool Function()? isCurrentSocket,
    bool background = false,
    bool fresh = false,
  }) async {
    waiting = hold != null;
    await hold?.future;
    return {};
  }
}
