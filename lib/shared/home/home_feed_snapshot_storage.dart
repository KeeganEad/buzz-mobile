import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../activity/solo_preview_invalidations.dart';
import '../relay/nostr_models.dart';
import '../relay/relay_provider.dart'
    show RelayConfig, myPubkeyProvider, relayConfigProvider;
import '../theme/community_theme_preference.dart';

const _version = 1;
const maxHomeFeedSnapshotCards = 500;
const maxHomeFeedSnapshotBytes = 512 * 1024;

final homeFeedSnapshotStorageProvider = Provider<HomeFeedSnapshotStorage?>(
  (ref) => null,
);

typedef HomeFeedSnapshotToken = ({String key, int epoch});

typedef HomeFeedSnapshotCard = ({
  String id,
  String channelId,
  String section,
  String source,
  String primaryId,
  String? threadId,
  List<NostrEvent> events,
  Set<String> mentionIds,
});

HomeFeedSnapshotCard _decodeHomeCard(Object? value) {
  final json = value as Map<String, dynamic>;
  final events = [
    for (final event in json['events'] as List)
      NostrEvent.fromJson(event as Map<String, dynamic>),
  ];
  final primaryId = json['primary'] as String;
  if (!events.any((event) => event.id == primaryId)) {
    throw const FormatException('Missing Home card message');
  }
  return (
    id: json['id'] as String,
    channelId: json['channel'] as String,
    section: json['section'] as String,
    source: json['source'] as String,
    primaryId: primaryId,
    threadId: json['thread'] as String?,
    events: events,
    mentionIds: Set<String>.from(json['mentions'] as List),
  );
}

Map<String, Object?> _encodeHomeCard(HomeFeedSnapshotCard card) => {
  'id': card.id,
  'channel': card.channelId,
  'section': card.section,
  'source': card.source,
  'primary': card.primaryId,
  'thread': card.threadId,
  'events': [for (final event in card.events) event.toJson()],
  'mentions': card.mentionIds.toList()..sort(),
};

final homeFeedSnapshotScopeProvider = Provider((ref) {
  final storage = ref.watch(homeFeedSnapshotStorageProvider);
  if (storage == null) return null;
  final pubkey = ref.watch(myPubkeyProvider);
  final relay = ref.watch(
    relayConfigProvider.select((config) => config.baseUrl),
  );
  return pubkey == null
      ? null
      : (storage: storage, token: storage.capture(pubkey, relay));
});

void pruneHomeFeedTargets(Ref ref, Set<String> targets) {
  if (targets.isEmpty) return;
  ref.read(soloPreviewInvalidationsProvider.notifier).add(targets);
  final scope = ref.read(homeFeedSnapshotScopeProvider);
  if (scope != null) scope.storage.prune(scope.token, targets).ignore();
}

class _Snapshot {
  Future<void>? loaded;
  List<HomeFeedSnapshotCard>? _cards;
  Set<String> _ids = const {};
  final invalidated = <String>{};
  final recentTargets = <String>{};
  String? digest;
  Object? pending;

  List<HomeFeedSnapshotCard>? get cards => _cards;
  set cards(List<HomeFeedSnapshotCard>? value) {
    _cards = value;
    _ids = value == null ? const {} : _eventIds(value).toSet();
  }

  /// Keeps the dropped cards' ids, so an edit to one still persists.
  void dropCards() => _cards = const [];

  /// Records the targets a saved or dropped card holds; true if any is new.
  bool invalidate(Set<String> targets) {
    var added = false;
    for (final id in targets) {
      if (_ids.contains(id) && invalidated.add(id)) added = true;
    }
    _trimOldest(invalidated);
    return added;
  }

  List<HomeFeedSnapshotCard> pruneCards(
    List<HomeFeedSnapshotCard> cards,
    Set<String> targets,
  ) {
    if (targets.isNotEmpty) {
      invalidated.addAll(_eventIds(cards).where(targets.contains));
      _trimOldest(invalidated);
    }
    return _pruneCards(cards, invalidated);
  }
}

/// Drops the oldest ids past the cap in one pass; insertion order is age.
void _trimOldest(Set<String> ids) {
  final excess = ids.length - _maxInvalidated;
  if (excess > 0) ids.removeAll(ids.take(excess).toList());
}

Iterable<String> _eventIds(List<HomeFeedSnapshotCard> cards) sync* {
  for (final card in cards) {
    for (final event in card.events) {
      yield event.id;
    }
  }
}

/// The last settled feed, under the app's private, non-backed-up cache root.
class HomeFeedSnapshotStorage extends ChangeNotifier {
  HomeFeedSnapshotStorage(Directory root)
    : _directory = Directory('${root.path}/home-feed');

  final Directory _directory;
  final _epochs = <String, int>{};
  final _snapshots = <String, _Snapshot>{};
  Future<void> _tail = Future.value();

  static String key(String pubkey, String relayUrl) {
    final relay = normalizeCommunityRelayUrl(
      RelayConfig(baseUrl: normalizeCommunityRelayUrl(relayUrl)).baseUrl,
    );
    final scope = '${pubkey.toLowerCase()}\n$relay';
    final digest = sha256.convert(utf8.encode(scope));
    return 'v$_version-$digest';
  }

  HomeFeedSnapshotToken capture(String pubkey, String relayUrl) {
    final scope = key(pubkey, relayUrl);
    return (key: scope, epoch: _epochs.putIfAbsent(scope, () => 0));
  }

  List<HomeFeedSnapshotCard>? read(HomeFeedSnapshotToken token) =>
      _epochs[token.key] == token.epoch ? _snapshots[token.key]?.cards : null;

  Future<void> load(HomeFeedSnapshotToken token) {
    final snapshot = _snapshot(token);
    if (snapshot == null) return Future.value();
    return snapshot.loaded ??= _enqueue(() async {
      try {
        final saved = await _readFile(_file(token.key).path);
        if (_epochs[token.key] != token.epoch || saved == null) return;
        snapshot.invalidated.addAll(saved.invalidated);
        snapshot.digest = saved.digest;
        final cards = snapshot.cards = snapshot.pruneCards(
          saved.cards,
          snapshot.recentTargets,
        );
        if (cards.length != saved.cards.length) {
          _persist(token, snapshot).ignore();
        }
        notifyListeners();
      } catch (_) {
        await _deleteFiles(token.key).catchError((Object error) {
          debugPrint('[HomeFeedSnapshotStorage] cache discard failed: $error');
        });
      }
    });
  }

  Future<void> write(
    HomeFeedSnapshotToken token,
    List<HomeFeedSnapshotCard> cards,
  ) async {
    final snapshot = _snapshot(token);
    if (snapshot == null) return;
    await load(token);
    if (_epochs[token.key] != token.epoch) return;
    snapshot.cards = snapshot.pruneCards(cards, snapshot.recentTargets);
    await _persist(token, snapshot);
  }

  /// Retire cards containing edited or deleted events, including tagless deletes.
  Future<void> prune(HomeFeedSnapshotToken token, Set<String> targets) async {
    if (targets.isEmpty) return;
    final snapshot = _snapshot(token);
    if (snapshot == null) return;
    // Keep recent targets for the next write, but persist only IDs that
    // actually suppress a card. Reaction removals cannot fill the file.
    snapshot.recentTargets.addAll(
      targets.where((id) => id.isNotEmpty && id.length <= 64),
    );
    _trimOldest(snapshot.recentTargets);
    await load(token);
    if (_epochs[token.key] != token.epoch) return;
    final previous = snapshot.cards;
    if (previous == null || !snapshot.invalidate(targets)) return;
    final cards = _pruneCards(previous, snapshot.invalidated);
    if (cards.length != previous.length) {
      snapshot.cards = cards;
      notifyListeners();
    }
    await _persist(token, snapshot);
  }

  _Snapshot? _snapshot(HomeFeedSnapshotToken token) =>
      _epochs[token.key] == token.epoch
      ? _snapshots.putIfAbsent(token.key, _Snapshot.new)
      : null;

  Future<void> _persist(HomeFeedSnapshotToken token, _Snapshot snapshot) {
    final pending = snapshot.pending = Object();
    bool current() =>
        _epochs[token.key] == token.epoch &&
        identical(snapshot.pending, pending);
    return _enqueue(() async {
      if (!current()) return;
      final saved = await _encodeSnapshot(
        snapshot.cards!,
        Set.of(snapshot.invalidated),
      );
      if (!current()) return;
      if (saved == null) {
        await _deleteFiles(token.key);
        snapshot.digest = null;
        if (current()) {
          snapshot.cards = null;
          notifyListeners();
        }
        return;
      }
      if (saved.droppedCards) {
        snapshot.dropCards();
        notifyListeners();
      }
      if (saved.digest == snapshot.digest) return;
      await _directory.create(recursive: true);
      final temp = await File(
        '${_directory.path}/${token.key}.tmp',
      ).writeAsBytes(saved.bytes, flush: true);
      if (!current()) return;
      await temp.rename(_file(token.key).path);
      snapshot.digest = saved.digest;
    });
  }

  Future<void> remove(String pubkey, String relayUrl) =>
      _removeKey(key(pubkey, relayUrl));

  Future<void> removeOrphans(Set<String> retained) async {
    try {
      final keys = {
        ..._epochs.keys,
        if (await _directory.exists())
          ...(await _directory.list(followLinks: false).toList()).map(
            (file) => file.uri.pathSegments.last.split('.').first,
          ),
      };
      await Future.wait([
        for (final key in keys.difference(retained)) _removeKey(key),
      ]);
    } catch (error) {
      debugPrint('[HomeFeedSnapshotStorage] orphan cleanup failed: $error');
    }
  }

  Future<void> _removeKey(String key) {
    _epochs[key] = (_epochs[key] ?? 0) + 1;
    _snapshots.remove(key);
    notifyListeners();
    return _enqueue(() => _deleteFiles(key));
  }

  Future<void> _deleteFiles(String key) async {
    for (final file in [_file(key), File('${_directory.path}/$key.tmp')]) {
      if (await file.exists()) await file.delete();
    }
  }

  File _file(String key) => File('${_directory.path}/$key.json');

  Future<void> _enqueue(Future<void> Function() operation) {
    final pending = _tail.then((_) => operation());
    _tail = pending.then((_) {}, onError: (Object error) {});
    return pending;
  }
}

const _maxInvalidated = 4096;

List<HomeFeedSnapshotCard> _pruneCards(
  List<HomeFeedSnapshotCard> cards,
  Set<String> invalidated,
) => invalidated.isEmpty
    ? cards
    : [
        for (final card in cards)
          if (!card.events.any((event) => invalidated.contains(event.id))) card,
      ];

Future<
  ({List<HomeFeedSnapshotCard> cards, Set<String> invalidated, String digest})?
>
_readFile(String path) => Isolate.run(() {
  final file = File(path);
  if (!file.existsSync()) return null;
  if (file.lengthSync() > _maxFileBytes) {
    throw const FormatException('Home snapshot size');
  }
  final bytes = file.readAsBytesSync();
  final json = jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>;
  final cards = json['cards'] as List;
  final invalidated = Set<String>.from(
    (json['invalidated'] as List?) ?? const [],
  );
  if (json['version'] != _version ||
      json['count'] != cards.length ||
      cards.length > maxHomeFeedSnapshotCards ||
      invalidated.length > _maxInvalidated) {
    throw const FormatException('Home snapshot envelope');
  }
  return (
    cards: _pruneCards(cards.map(_decodeHomeCard).toList(), invalidated),
    invalidated: invalidated,
    digest: sha256.convert(bytes).toString(),
  );
});

/// The invalidated ids sit outside the cards' budget: they must outlive cards
/// that no longer fit, or a later checkpoint could restore an edited original.
const _maxFileBytes = 2 * maxHomeFeedSnapshotBytes;

Future<({List<int> bytes, String digest, bool droppedCards})?> _encodeSnapshot(
  List<HomeFeedSnapshotCard> cards,
  Set<String> invalidated,
) => Isolate.run(() {
  if (invalidated.length > _maxInvalidated) return null;
  List<int> encode(List<HomeFeedSnapshotCard> cards) => utf8.encode(
    jsonEncode({
      'version': _version,
      'count': cards.length,
      'cards': cards.map(_encodeHomeCard).toList(),
      if (invalidated.isNotEmpty) 'invalidated': invalidated.toList(),
    }),
  );
  final empty = encode(const []);
  var bytes = cards.isEmpty || !_cardsMayFit(cards) ? empty : encode(cards);
  if (bytes.length - empty.length > maxHomeFeedSnapshotBytes) bytes = empty;
  if (bytes.length > _maxFileBytes) return null;
  return (
    bytes: bytes,
    digest: sha256.convert(bytes).toString(),
    droppedCards: cards.isNotEmpty && identical(bytes, empty),
  );
});

bool _cardsMayFit(List<HomeFeedSnapshotCard> cards) {
  if (cards.length > maxHomeFeedSnapshotCards) return false;
  var estimate = 0;
  // UTF-16 lengths are a cheap lower bound before JSON escaping and UTF-8.
  for (final card in cards) {
    estimate +=
        card.id.length +
        card.channelId.length +
        card.source.length +
        card.section.length +
        card.primaryId.length +
        (card.threadId?.length ?? 0);
    for (final event in card.events) {
      estimate +=
          event.id.length +
          event.pubkey.length +
          event.sig.length +
          event.content.length;
      for (final tag in event.tags) {
        for (final field in tag) {
          estimate += field.length;
        }
      }
      if (estimate > maxHomeFeedSnapshotBytes) return false;
    }
  }
  return true;
}
