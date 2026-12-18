import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:flutter/services.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sqlite3/sqlite3.dart';

import '../community/community_provider.dart';
import '../drafts/compose_drafts_provider.dart';
import '../relay/relay.dart';
import '../mentions/mention_tags.dart';

/// A local community and its signing identity.
typedef TextOutboxScope = ({String communityId, String pubkey});

/// The recoverable states of a queued text send. A pending send is delivered
/// automatically; a failed one waits for Retry or Discard. An unconfirmed one
/// may have been delivered and then deleted, so only the user can send it
/// again.
enum TextOutboxStatus { pending, failed, unconfirmed }

/// Text and addressing settled by the composer before contacting the relay.
typedef TextOutboxDraft = ({
  String channelId,
  String? parentId,
  String? rootId,
  String text,
  String content,
  List<String> recipients,
  List<List<String>> tags,

  /// Solo agents the viewer didn't type; each is rechecked before delivery.
  List<String> implicitSoloAgents,
  bool personal,
  // A DM's partners, so its tags are decided when it's signed. Null outside
  // a DM, and for rows saved by builds that settled tags when queued.
  List<String>? dmPartners,
  // A DM's typed mentions, plus a 1:1 partner known to be an agent when
  // queued, which this build signs with the partner rule.
  // [recipients] keeps the full settled list a build from main sends as is,
  // and is rewritten to the signed tags with the signature. Null wherever
  // [dmPartners] is.
  List<String>? mentions,
});

/// One durable send, identified locally before it has a signed event.
final class TextOutboxMessage {
  TextOutboxMessage._(Row row)
    : ordered =
          row['solo_order'] == '1' ||
          (row['id'] as String).startsWith('ordered-'),
      id = row['id'] as String,
      draft = (
        channelId: row['channel_id'] as String,
        parentId: row['parent_id'] as String?,
        rootId: row['root_id'] as String?,
        text: row['text'] as String,
        content: row['content'] as String,
        recipients: (jsonDecode(row['recipients'] as String) as List)
            .cast<String>(),
        tags: [
          for (final tag in jsonDecode(row['tags'] as String) as List)
            (tag as List).cast<String>(),
        ],
        // One key, as earlier releases stored it, or several joined by commas.
        implicitSoloAgents: switch (row['solo_agent']) {
          final String keys when keys.isNotEmpty => keys.split(','),
          _ => const <String>[],
        },
        personal: row['personal'] == 1,
        dmPartners: switch (row['dm_partners']) {
          final String data => (jsonDecode(data) as List).cast<String>(),
          _ => null,
        },
        mentions: switch (row['mentions']) {
          final String data => (jsonDecode(data) as List).cast<String>(),
          _ => null,
        },
      ),
      status = TextOutboxStatus.values.byName(row['status'] as String),
      signedEvent = switch (row['signed_event']) {
        final String data => NostrEvent.fromJson(
          jsonDecode(data) as Map<String, dynamic>,
        ),
        _ => null,
      };

  final bool ordered;
  final String id;
  final TextOutboxDraft draft;
  final TextOutboxStatus status;

  /// The exact bytes to republish. Cleared only once the relay can no longer
  /// take them and a strong read doesn't show them.
  final NostrEvent? signedEvent;
}

/// Supplies a backup-excluded directory before SQLite can write any text.
final textOutboxDirectoryProvider = FutureProvider<Directory?>((ref) async {
  if (Platform.isAndroid) {
    final support = await getApplicationSupportDirectory();
    return Directory(p.join(support.path, 'message-outbox'));
  }
  if (!Platform.isIOS) return null;
  final path = await const MethodChannel(
    'buzz/private_storage',
  ).invokeMethod<String>('messageOutboxDirectory');
  if (path == null) throw StateError('Message outbox storage unavailable.');
  return Directory(path);
});

/// The app-wide serial writer for the durable text outbox.
final textOutboxStoreProvider = Provider<TextOutboxStore>((ref) {
  final store = TextOutboxStore(
    directory: () => ref.read(textOutboxDirectoryProvider.future),
    keepClaim: (scope) {
      if (ref.read(activeCommunityProvider).value?.id != scope.communityId ||
          ref.read(myPubkeyProvider) != scope.pubkey) {
        return true;
      }
      return ref.read(composeDraftsProvider.notifier).hasOrderedClaim;
    },
  );
  ref.onDispose(store.close);
  return store;
});

/// Stores user-generated text separately from the disposable message cache.
final class TextOutboxStore {
  TextOutboxStore({
    required Future<Directory?> Function() directory,
    this.keepClaim,
  }) : _directory = directory;

  final Future<Directory?> Function() _directory;
  final bool Function(TextOutboxScope)? keepClaim;
  final _claiming = <TextOutboxScope, int>{};

  // An older client can reuse the ID without writing an ordering marker.
  // Fence cleanup from before the draft write until its snapshot settles.
  Future<T> reserveOrder<T>(
    TextOutboxScope scope,
    Future<T> Function() save,
  ) async {
    _claiming.update(scope, (n) => n + 1, ifAbsent: () => 1);
    try {
      await _run<void>(
        (db) {
          if (db == null) throw StateError('Outbox unavailable.');
        },
        scope: scope,
        create: true,
        mayAddOrder: true,
      );
      return await save();
    } finally {
      if (_claiming.update(scope, (n) => n - 1) == 0) _claiming.remove(scope);
    }
  }

  final _changes = StreamController<int>.broadcast();
  int _revision = 0;

  Future<void> _tail = Future.value();
  final _retiring = <String, int>{};

  /// Completes when startup has removed sends for memberships no longer
  /// saved. Delivery waits for it, so an orphan never replays.
  Future<void> reconciled = Future.value();

  /// Fires after a successful write so readers can refresh.
  Stream<int> get changes => _changes.stream;

  /// Releases listeners after queued database operations have settled.
  void close() => unawaited(_tail.whenComplete(_changes.close));

  /// Whether community removal currently prevents new sends.
  bool isRetiring(String communityId) => _retiring.containsKey(communityId);

  /// Fences delivery and enqueue while the saved community is removed.
  void beginRemoval(String communityId) {
    _retiring.update(communityId, (depth) => depth + 1, ifAbsent: () => 1);
  }

  /// Releases the fence after the membership and database operations settle.
  void endRemoval(String communityId) {
    final depth = _retiring[communityId] ?? 0;
    if (depth > 1) {
      _retiring[communityId] = depth - 1;
      return;
    }
    _retiring.remove(communityId);
    _changes.add(++_revision);
  }

  /// Commits a send and any event from an ambiguous publish in one write.
  Future<void> enqueue(
    TextOutboxScope scope,
    String id,
    TextOutboxDraft draft, {
    bool ordered = false,
    NostrEvent? possiblySent,
  }) => _run(
    (db) {
      if (db == null) throw StateError('Message outbox storage unavailable.');
      if (possiblySent != null && possiblySent.pubkey != scope.pubkey) {
        throw StateError('The queued message belongs to another signer.');
      }
      db.execute(
        '''
      INSERT INTO outbox (
        id, community_id, pubkey, channel_id, parent_id, root_id, text,
        content, recipients, tags, solo_agent, personal, dm_partners,
        mentions, signed_event, solo_order
      ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
      ON CONFLICT(id) DO NOTHING
      ''',
        [
          id,
          scope.communityId,
          scope.pubkey,
          draft.channelId,
          draft.parentId,
          draft.rootId,
          draft.text,
          draft.content,
          jsonEncode(draft.recipients),
          jsonEncode(draft.tags),
          draft.implicitSoloAgents.isEmpty
              ? null
              : draft.implicitSoloAgents.join(','),
          draft.personal ? 1 : 0,
          switch (draft.dmPartners) {
            final partners? => jsonEncode(partners),
            null => null,
          },
          switch (draft.mentions) {
            final mentions? => jsonEncode(mentions),
            null => null,
          },
          possiblySent == null ? null : jsonEncode(possiblySent.toJson()),
          ordered ? '1' : null,
        ],
      );
    },
    create: true,
    mayAddOrder: ordered || id.startsWith('ordered-'),
    write: true,
    scope: scope,
    changedId: id,
  );

  // The first lookup loads only ordering metadata. Subsequent writes
  // update the changed entry before releasing the serial reader.
  final _mutations = <TextOutboxScope?, int>{};
  final _orders = <TextOutboxScope, Map<String, _Order>>{};
  final _unavailable = <TextOutboxScope, DateTime>{};

  Future<bool> hasOrderedSend(
    TextOutboxScope scope,
    String channelId, [
    List<String> recipients = const [],
  ]) async {
    if (!_orders.containsKey(scope) ||
        _mutations.containsKey(scope) ||
        _mutations.containsKey(null)) {
      await _tail;
    }
    if (_unavailable[scope]?.isAfter(DateTime.now()) ?? false) {
      throw StateError('Pending recipients unavailable.');
    }
    try {
      final pending =
          _orders[scope] ??
          await _run<Map<String, _Order>>(
            (db) => _readOrders(db, scope),
            load: scope,
          );
      return pending.values.any(
        (entry) =>
            entry.channel == channelId &&
            (entry.keys.isEmpty ||
                recipients.isEmpty ||
                recipients.any(entry.keys.contains)),
      );
    } catch (_) {
      _unavailable[scope] = DateTime.now().add(const Duration(seconds: 5));
      rethrow;
    }
  }

  /// Reads the scope in original commit order.
  Future<List<TextOutboxMessage>> list(TextOutboxScope scope) async {
    final rows = await _run<List<TextOutboxMessage>>(
      (db) => [
        for (final row
            in db?.select(
                  'SELECT * FROM outbox WHERE community_id = ? AND pubkey = ? '
                  'ORDER BY rowid',
                  [scope.communityId, scope.pubkey],
                ) ??
                const <Row>[])
          TextOutboxMessage._(row),
      ],
    );

    return rows;
  }

  /// Saves the signed bytes before they can reach the relay, and the
  /// recipients they were signed with in the same write, so a build from
  /// main retrying the row rebuilds the same tags and republishes it.
  Future<void> saveSignature(
    TextOutboxScope scope,
    String id,
    NostrEvent event,
  ) => _run(
    (db) {
      _update(db, scope, id, 'signed_event = ?, recipients = ?', [
        jsonEncode(event.toJson()),
        jsonEncode(readMentionTags(event.tags).mentions),
      ]);
    },
    write: true,
    scope: scope,
    changedId: id,
  );

  /// Waits for Send again, which signs again: the relay can't take the saved
  /// event, and a read missing it can't tell undelivered from deleted.
  Future<void> markUnconfirmed(TextOutboxScope scope, String id) => _run(
    (db) {
      _update(
        db,
        scope,
        id,
        "status = 'unconfirmed', signed_event = NULL",
        const [],
      );
    },
    write: true,
    scope: scope,
    changedId: id,
  );

  /// Only for a freshly signed row stopped at the first socket fence.
  Future<void> clearUnpublishedSignature(
    TextOutboxScope scope,
    TextOutboxMessage message,
  ) => _run(
    (db) => _update(
      db,
      scope,
      message.id,
      'signed_event = NULL, recipients = ?',
      [jsonEncode(message.draft.recipients)],
    ),
    write: true,
    scope: scope,
    changedId: message.id,
  );

  /// Persists a pending or failed status.
  Future<void> setStatus(
    TextOutboxScope scope,
    String id,
    TextOutboxStatus status,
  ) => _run(
    (db) {
      _update(db, scope, id, 'status = ?', [status.name]);
    },
    write: true,
    scope: scope,
    changedId: id,
  );

  final _requeued = <(TextOutboxScope, String)>{};
  bool takeRetry(TextOutboxScope scope, String id) =>
      _requeued.remove((scope, id));

  /// Requeues a failed or unconfirmed row. A saved signature is republished
  /// unchanged.
  Future<void> retry(TextOutboxScope scope, String id) => _run<bool>(
    (db) {
      db?.execute(
        "UPDATE outbox SET status = 'pending' WHERE community_id = ? "
        "AND pubkey = ? AND id = ? AND status != 'pending'",
        [scope.communityId, scope.pubkey, id],
      );
      return db?.updatedRows == 1;
    },
    write: true,
    scope: scope,
    changedId: id,
    requeue: true,
  ).then<void>((_) {});

  // Fence snapshots already held by the runner while retiring a pending
  // row. A publish already on the wire cannot be recalled.
  final _passes = <Set<(TextOutboxScope, String)>>{};
  Set<(TextOutboxScope, String)> beginPass() {
    final ids = <(TextOutboxScope, String)>{};
    _passes.add(ids);
    return ids;
  }

  void endPass(Set<(TextOutboxScope, String)> ids) => _passes.remove(ids);
  Future<void> stopRetrying(TextOutboxScope scope, String id) async {
    for (final pass in _passes) {
      pass.add((scope, id));
    }
    try {
      await _run(
        (db) {
          db?.execute(
            'DELETE FROM outbox WHERE community_id = ? AND pubkey = ? AND id = ? AND $_orderedPredicate',
            [scope.communityId, scope.pubkey, id],
          );
        },
        write: true,
        scope: scope,
        changedId: id,
      );
    } catch (_) {
      _changes.add(++_revision);
      rethrow;
    }
  }

  /// Deletes a recoverable row if the user still sees a terminal status.
  Future<void> discard(TextOutboxScope scope, String id) => _run(
    (db) {
      db?.execute(
        'DELETE FROM outbox WHERE community_id = ? AND pubkey = ? '
        "AND id = ? AND status != 'pending'",
        [scope.communityId, scope.pubkey, id],
      );
    },
    write: true,
    scope: scope,
    changedId: id,
  );

  /// Whether a removal confirmation should warn about saved sends.
  Future<bool> hasMessages({String? communityId}) => _run(
    (db) =>
        db?.select(
          communityId == null
              ? 'SELECT 1 FROM outbox LIMIT 1'
              : 'SELECT 1 FROM outbox WHERE community_id = ? LIMIT 1',
          [?communityId],
        ).isNotEmpty ??
        false,
  );

  /// The presence check fails conservatively if the store cannot be read.
  Future<bool> shouldWarnBeforeRemoval({String? communityId}) async {
    try {
      return await hasMessages(communityId: communityId);
    } catch (_) {
      return true;
    }
  }

  /// Removes an accepted or explicitly discarded send.
  Future<void> remove(TextOutboxScope scope, String id) => _run(
    (db) {
      db?.execute(
        'DELETE FROM outbox WHERE community_id = ? AND pubkey = ? AND id = ?',
        [scope.communityId, scope.pubkey, id],
      );
    },
    write: true,
    scope: scope,
    changedId: id,
  );

  /// Removes every send for a community whose local membership was removed.
  Future<void> removeCommunity(String communityId) => _run((db) {
    db?.execute('DELETE FROM outbox WHERE community_id = ?', [communityId]);
  }, write: true);

  /// Drops scopes absent from the persisted community list before replay.
  Future<void> removeOrphans(
    Set<TextOutboxScope> retained, {
    Set<String> unknownSigners = const {},
  }) => _run((db) {
    if (db == null) return;
    _transaction(db, () {
      for (final row in db.select(
        'SELECT DISTINCT community_id, pubkey FROM outbox',
      )) {
        final scope = (
          communityId: row['community_id'] as String,
          pubkey: row['pubkey'] as String,
        );
        if (retained.contains(scope) ||
            unknownSigners.contains(scope.communityId)) {
          continue;
        }
        db.execute('DELETE FROM outbox WHERE community_id = ? AND pubkey = ?', [
          scope.communityId,
          scope.pubkey,
        ]);
      }
    });
  }, write: true);

  Future<T> _run<T>(
    T Function(Database?) operation, {
    bool requeue = false,
    bool create = false,
    bool mayAddOrder = false,
    bool write = false,
    TextOutboxScope? scope,
    String? changedId,
    TextOutboxScope? load,
  }) {
    if (write) _mutations.update(scope, (n) => n + 1, ifAbsent: () => 1);
    final result = _tail.then((_) async {
      if (scope != null && isRetiring(scope.communityId)) {
        throw StateError('The community is being removed.');
      }
      final directory = await _directory();
      final path = directory == null
          ? null
          : p.join(directory.path, 'outbox.sqlite');
      final account = load ?? scope;
      final retain =
          account != null &&
          (_claiming.containsKey(account) ||
              ((write || load != null) && (keepClaim?.call(account) ?? false)));
      final (result, orders) = path == null
          ? (operation(null), null)
          : await _runOnDisk(
              path,
              create,
              write,
              load != null,
              load ?? scope,
              mayAddOrder,
              retain,
              _withOrders(
                operation,
                write ? scope : null,
                _orders.containsKey(scope) ? changedId : null,
              ),
            );
      // Marker-only reservations must not materialize the pending queue.
      assert(write || orders == null);
      if (requeue && result == true) _requeued.add((scope!, changedId!));
      if (load != null) {
        _orders[load] = result as Map<String, _Order>;
        _unavailable.remove(load);
      }
      if (write) {
        _unavailable.remove(scope);
        if (scope == null) {
          _orders.clear();
          _unavailable.clear();
        } else if (orders == null) {
          _orders.remove(scope);
        } else if (_orders.containsKey(scope) && changedId != null) {
          _orders[scope]!
            ..remove(changedId)
            ..addAll(orders);
        } else {
          _orders[scope] = orders;
        }
        _changes.add(++_revision);
      }
      return result;
    });
    _tail = result
        .then<void>((_) {}, onError: (Object _, StackTrace _) {})
        .whenComplete(() {
          if (write && _mutations.update(scope, (n) => n - 1) == 0) {
            _mutations.remove(scope);
          }
        });
    return result;
  }
}

typedef _Order = ({String channel, Set<String> keys});
const _storedOrder = "(solo_order = '1' OR id GLOB 'ordered-*')";
const _orderedPredicate = "status = 'pending' AND $_storedOrder";

Map<String, _Order> _readOrders(
  Database? db,
  TextOutboxScope scope, [
  String? id,
]) {
  if (db == null) return {};
  final filter = id == null ? '' : ' AND id = ?';
  return {
    for (final row in db.select(
      'SELECT id, channel_id, recipients, solo_agent FROM outbox '
      'WHERE community_id = ? AND pubkey = ? AND $_orderedPredicate$filter',
      [scope.communityId, scope.pubkey, ?id],
    ))
      row['id'] as String: (
        channel: row['channel_id'] as String,
        keys: <String>{
          ...(jsonDecode(row['recipients'] as String) as List).cast<String>(),
          ...?(row['solo_agent'] as String?)?.split(','),
        },
      ),
  };
}

(T, Map<String, _Order>?) Function(Database?) _withOrders<T>(
  T Function(Database?) operation,
  TextOutboxScope? scope,
  String? id,
) => (db) {
  final result = operation(db);
  if (scope == null || db == null) return (result, null);
  try {
    return (result, _readOrders(db, scope, id));
  } catch (_) {
    // Never turn an already committed write into a failed submission.
    return (result, null);
  }
};

void _update(
  Database? db,
  TextOutboxScope scope,
  String id,
  String set,
  List<Object?> values,
) {
  db?.execute(
    'UPDATE outbox SET $set '
    'WHERE community_id = ? AND pubkey = ? AND id = ?',
    [...values, scope.communityId, scope.pubkey, id],
  );
  if (db?.updatedRows != 1) throw StateError('The queued message changed.');
}

Future<T> _runOnDisk<T>(
  String path,
  bool create,
  bool write,
  bool orderingRead,
  TextOutboxScope? account,
  bool mayAddOrder,
  bool retain,
  T Function(Database?) operation,
) => Isolate.run(() {
  if (!create && !File(path).existsSync()) {
    return operation(null);
  }
  if (create) File(path).parent.createSync(recursive: true);
  File marker(String community, String signer) => File(
    '$path.orders-${sha256.convert(utf8.encode(jsonEncode([community, signer])))}',
  );
  final migrated = File('$path.scoped-orders');
  final possible = account == null
      ? null
      : marker(account.communityId, account.pubkey);
  try {
    final db = sqlite3.open(path);
    try {
      db.execute('PRAGMA synchronous = FULL');
      db.execute('PRAGMA secure_delete = ON');
      _migrate(db);
      db.execute(
        'CREATE INDEX IF NOT EXISTS outbox_ordered ON outbox(community_id, pubkey, id) WHERE $_orderedPredicate',
      );
      db.execute(
        'CREATE INDEX IF NOT EXISTS outbox_stored_orders ON outbox(community_id, pubkey) WHERE $_storedOrder',
      );
      // Older builds can retry even failed or unconfirmed rows without
      // updating sidecars. Index all stored orders on the first readable open.
      if (!migrated.existsSync()) {
        for (final row in db.select(
          'SELECT DISTINCT community_id, pubkey FROM outbox WHERE $_storedOrder',
        )) {
          marker(
            row['community_id'] as String,
            row['pubkey'] as String,
          ).writeAsStringSync('1', flush: true);
        }
        migrated.writeAsStringSync('1', flush: true);
      }
      if (mayAddOrder && possible != null && !possible.existsSync()) {
        possible.writeAsStringSync('1', flush: true);
      }
      final result = operation(db);
      if (!retain &&
          (write || orderingRead) &&
          possible != null &&
          account != null &&
          possible.existsSync()) {
        try {
          if (db.select(
            'SELECT 1 FROM outbox INDEXED BY outbox_stored_orders WHERE community_id = ? AND pubkey = ? AND $_storedOrder LIMIT 1',
            [account.communityId, account.pubkey],
          ).isEmpty) {
            possible.deleteSync();
          }
        } on FileSystemException {
          // The committed database operation remains authoritative.
        } on SqliteException {
          // Never report a committed enqueue as failed.
        }
      }
      return result;
    } finally {
      db.close();
    }
  } on SqliteException {
    if (orderingRead &&
        possible != null &&
        !possible.existsSync() &&
        (migrated.existsSync() ||
            !File('$path.ordered-sends-possible').existsSync())) {
      return operation(null);
    }
    rethrow;
  }
});

void _transaction(Database db, void Function() body) {
  db.execute('BEGIN IMMEDIATE');
  try {
    body();
    db.execute('COMMIT');
  } catch (_) {
    db.execute('ROLLBACK');
    rethrow;
  }
}

void _migrate(Database db) {
  const version = 3;
  // Nullable columns added in place keep the format readable by builds
  // without them: they insert and read named columns, so the version stays 3
  // and a build from main still sends after this one opened the database.
  const added = ['dm_partners', 'mentions', 'solo_order'];
  List<String> missingColumns() {
    final columns = {
      for (final column in db.select('PRAGMA table_info(outbox)'))
        column['name'] as String,
    };
    return [
      for (final name in added)
        if (!columns.contains(name)) name,
    ];
  }

  // Version 4 came from an unreleased build of this format that stored
  // dm_partners under its own version; it holds no other change.
  if (db.userVersion case 1 || 2 || 3 || 4) {
    if (db.userVersion == version && missingColumns().isEmpty) return;
    _transaction(db, () {
      // Decided again under the write lock, in case another open migrated
      // the database first.
      final from = db.userVersion;
      // Rows from earlier builds keep the recipients settled when queued.
      for (final name in missingColumns()) {
        db.execute('ALTER TABLE outbox ADD COLUMN $name TEXT');
      }
      if (from == version) return;
      if (from case 1 || 2) {
        // Earlier builds marked a send unconfirmed from an attempt counter
        // and a read that could miss. Their saved bytes are republished
        // instead: the relay accepts them, reports a duplicate, or refuses
        // them as expired before a strong read decides. Their may_have_sent
        // column is no longer read.
        db.execute(
          "UPDATE outbox SET status = 'pending' WHERE status = 'unconfirmed'",
        );
      }
      db.userVersion = version;
    });
    return;
  }
  if (db.userVersion != 0) {
    throw StateError('Unsupported message outbox format.');
  }
  // Future versions migrate in this same transaction. Keep signed_event
  // verbatim and leave user text intact if any migration step fails.
  _transaction(db, () {
    db.execute('''
      CREATE TABLE outbox (
        id TEXT NOT NULL UNIQUE,
        community_id TEXT NOT NULL,
        pubkey TEXT NOT NULL,
        channel_id TEXT NOT NULL,
        parent_id TEXT,
        root_id TEXT,
        text TEXT NOT NULL,
        content TEXT NOT NULL,
        recipients TEXT NOT NULL,
        tags TEXT NOT NULL,
        solo_agent TEXT,
        personal INTEGER NOT NULL,
        dm_partners TEXT,
        mentions TEXT,
        status TEXT NOT NULL DEFAULT 'pending',
        solo_order TEXT,
        signed_event TEXT
      )
      ''');
    db.execute('CREATE INDEX outbox_scope ON outbox(community_id, pubkey)');
    db.userVersion = version;
  });
}
