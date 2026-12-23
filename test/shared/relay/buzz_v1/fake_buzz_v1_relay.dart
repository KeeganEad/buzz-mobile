import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:crypto/crypto.dart' show sha256;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

/// A relay's `/buzz/v1` activity API in memory, modelled on block/buzz
/// `docs/buzz-v1-activity.md`: page one with totals and a marker, `before`
/// pages, `since` reads of what changed, `reset`, and NIP-98 checked on
/// every request. Requests it refuses answer 401.
class FakeBuzzV1Relay {
  FakeBuzzV1Relay({required this.pubkey, this.pageSize = 500});

  /// The only key it accepts requests from.
  final String pubkey;

  /// Rows per page; a real relay sends at most the `limit` asked for.
  int pageSize;

  final _rows = <String, Map<String, Object?>>{};
  final _changedAt = <String, int>{};
  final _removedAt = <String, ({Map<String, String> entry, int version})>{};
  int _version = 1;

  /// Markers it no longer accepts: a `since` read with one answers `reset`.
  final expired = <String>{};

  /// How many versions before a `since` marker rows are sent again, as a
  /// real relay repeats rows changed in the 30 seconds before it.
  int repeatVersions = 0;

  /// Responses sent instead of the next requests' answers, oldest first.
  final queued = <FutureOr<http.Response>>[];
  final _failAt = <int, http.Response>{};
  final requests = <http.Request>[];
  final authEventIds = <String>[];
  final intents = <Object?>[];
  int refusedAuth = 0;

  String get marker => '$_version.0';

  void put(Map<String, Object?> row) {
    final key = '${row['kind']}:${row['id']}';
    _version++;
    _rows[key] = row;
    _changedAt[key] = _version;
    _removedAt.remove(key);
  }

  void remove(String kind, String id) {
    final key = '$kind:$id';
    _version++;
    _rows.remove(key);
    _changedAt.remove(key);
    _removedAt[key] = (entry: {'kind': kind, 'id': id}, version: _version);
  }

  final _follows = <String, ({Map<String, Object?> wire, int seq})>{};
  int _followSeq = 0;

  /// What the relay holds for [root], as it sends it.
  Map<String, Object?>? followOf(String root) => _follows[root]?.wire;

  /// A choice from any device: kept only when made later than the one held,
  /// or, in the same second, when it is the unfollow.
  void follow(String channel, String root, String follow, int at) {
    final held = _follows[root]?.wire;
    final heldAt = held?['at'] as int? ?? -1;
    if (at < heldAt || at == heldAt && follow != 'unfollowed') return;
    _follows[root] = (
      wire: {
        'channel_id': channel,
        'root_id': root,
        'follow': follow,
        'at': at,
      },
      seq: ++_followSeq,
    );
  }

  /// Answers the request after the next [skip] with [response].
  void failAfter(int skip, http.Response response) =>
      _failAt[requests.length + skip] = response;

  Completer<void>? hold;
  late final client = MockClient(_handle);

  Future<http.Response> _handle(http.Request request) async {
    requests.add(request);
    await hold?.future;
    if (!_authorized(request)) {
      refusedAuth++;
      return _json(401, {
        'error': {'code': 'unauthorized', 'request_id': 'r-auth'},
      });
    }
    if (queued.isNotEmpty) return queued.removeAt(0);
    if (_failAt.remove(requests.length - 1) case final response?) {
      return response;
    }
    final path = request.url.path;
    if (request.method == 'GET' && path == '/buzz/v1/me/activity') {
      return _json(200, _activity(request.url.queryParameters));
    }
    if (request.method == 'GET' && path == '/buzz/v1/me/follows') {
      final after = int.parse(request.url.queryParameters['after']!);
      final changed = _follows.values.where((f) => f.seq > after).toList();
      return _json(200, {
        'follows': [for (final follow in changed) follow.wire],
        'next': _followSeq,
        'more': false,
        'reset': after > _followSeq,
      });
    }
    if (request.method == 'POST' && path == '/buzz/v1/me/read-state') {
      final sent = (jsonDecode(request.body) as Map)['intents'] as List;
      intents.addAll(sent);
      for (final intent in sent.cast<Map<String, Object?>>()) {
        if (intent['type'] == 'set_follow') {
          final target = intent['target'] as Map;
          follow(
            target['channel_id'] as String,
            target['root_id'] as String,
            intent['follow'] as String,
            intent['at'] as int,
          );
        }
      }
      // The relay tags each outcome: `{"status": "applied"}`, never a bare
      // string (block/buzz `personal_read/model.rs` `IntentOutcome`).
      return _json(200, {
        'outcomes': [
          for (final _ in sent) {'status': 'applied'},
        ],
        'follows': [
          for (final intent in sent.cast<Map<String, Object?>>())
            if (intent['type'] == 'set_follow')
              _follows[(intent['target'] as Map)['root_id']]!.wire,
        ],
      });
    }
    return _json(404, {
      'error': {'code': 'not_found', 'request_id': 'r-404'},
    });
  }

  /// NIP-98 as the relay checks it: kind 27235 from [pubkey], a valid
  /// signature, `u` the exact URL with its query, `method`, fresh, and for a
  /// body the hash of exactly those bytes.
  bool _authorized(http.Request request) {
    final header = request.headers['authorization'] ?? '';
    if (!header.startsWith('Nostr ')) return false;
    final event =
        jsonDecode(utf8.decode(base64.decode(header.substring(6)))) as Map;
    final tags = {
      for (final tag in event['tags'] as List) (tag as List)[0]: tag[1],
    };
    final age =
        DateTime.now().millisecondsSinceEpoch ~/ 1000 -
        (event['created_at'] as int);
    final payload = request.bodyBytes.isEmpty
        ? null
        : sha256.convert(request.bodyBytes).toString();
    final valid =
        event['kind'] == 27235 &&
        event['pubkey'] == pubkey &&
        tags['u'] == request.url.toString() &&
        tags['method'] == request.method &&
        age.abs() <= 120 &&
        (payload == null || tags['payload'] == payload) &&
        verifySchnorrHex(
          publicKey: event['pubkey'] as String,
          messageHex: event['id'] as String,
          signature: event['sig'] as String,
        );
    if (valid) authEventIds.add(event['id'] as String);
    return valid;
  }

  List<Map<String, Object?>> get _ordered =>
      _rows.values.toList()
        ..sort((a, b) => (b['at'] as int).compareTo(a['at'] as int));

  Map<String, int> _totals() {
    final totals = {'channel': 0, 'dm': 0, 'solo': 0, 'thread': 0};
    for (final row in _rows.values) {
      if (row['unread'] == true) {
        totals.update(row['kind'] as String, (n) => n + 1);
      }
    }
    return {...totals, 'mention': 0};
  }

  Map<String, Object?> _activity(Map<String, String> query) {
    if (query['since'] case final since?) {
      if (expired.contains(since)) {
        return {'rows': [], 'removed': [], 'reset': true};
      }
      final from = int.parse(since.split('.').first);
      final changed = [
        for (final MapEntry(:key, :value) in _rows.entries)
          if (_changedAt[key]! > from - repeatVersions) value,
      ];
      final removed = [
        for (final gone in _removedAt.values)
          if (gone.version > from) gone.entry,
      ];
      final any = changed.isNotEmpty || removed.isNotEmpty;
      return {
        'rows': changed,
        'removed': removed,
        'totals': any ? _totals() : null,
        'marker': marker,
      };
    }
    final rows = _ordered;
    final start = int.parse(query['before'] ?? '0');
    final end = (start + pageSize).clamp(0, rows.length);
    final first = start == 0;
    return {
      'rows': rows.sublist(start, end),
      'removed': [],
      'totals': first ? _totals() : null,
      'next': end < rows.length ? '$end' : null,
      'marker': first ? marker : null,
    };
  }

  static http.Response _json(int status, Object body) => http.Response(
    jsonEncode(body),
    status,
    headers: {'content-type': 'application/json'},
  );
}

String hex(String c) => c * 64;

Map<String, Object?> channelRow(
  String id, {
  required int at,
  bool unread = false,
  String kind = 'channel',
  String text = 'hello',
}) => {
  'kind': kind,
  'id': id,
  'channel_id': id,
  'at': at,
  'preview': {
    'id': hex('e'),
    'pubkey': hex('b'),
    'created_at': at,
    'text': text,
  },
  'unread': unread,
  'state': 'default',
};

Map<String, Object?> threadRow(
  String root,
  String channel, {
  required int at,
  bool unread = false,
}) => {
  'kind': 'thread',
  'id': root,
  'channel_id': channel,
  'root_id': root,
  'at': at,
  'preview': null,
  'unread': unread,
  'state': 'default',
};
