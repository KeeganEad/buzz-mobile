import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:buzz/shared/channels/saved_message_store.dart';
import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:buzz/shared/diagnostics/diagnostic_reporter.dart';
import 'package:buzz/shared/relay/nostr_models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';

const _identity = (communityId: 'community-one', pubkey: 'viewer-one');
const _otherIdentity = (communityId: 'community-one', pubkey: 'viewer-two');
const _otherCommunity = (communityId: 'community-two', pubkey: 'viewer-one');
const _channel = (channelId: 'channel-one', rootId: '');
const _otherChannel = (channelId: 'channel-two', rootId: '');
const _thirdChannel = (channelId: 'channel-three', rootId: '');
const _secret =
    '0000000000000000000000000000000000000000000000000000000000000001';

NostrEvent _message(
  SavedMessagePage page,
  String text, {
  int kind = EventKind.streamMessage,
  String? target,
  int createdAt = 1700000000,
}) => NostrEvent.fromJson(
  jsonDecode(
        signNostrEvent(
          kind: kind,
          content: text,
          secretKey: _secret,
          createdAt: createdAt,
          tags: [
            ['h', page.channelId],
            if (target != null) ['e', target],
          ],
        ).toJson(),
      )
      as Map<String, dynamic>,
);

({int tracked, int pruned}) _channelRecords(Directory temp) {
  final file = Directory(
    '${temp.path}/saved_messages',
  ).listSync().whereType<File>().single;
  final db = sqlite3.open(file.path, mode: OpenMode.readOnly);
  try {
    int count(String table) =>
        db.select('SELECT COUNT(*) AS n FROM $table').single['n'] as int;
    return (
      tracked: count('tracked_channel_pages'),
      pruned: count('pruned_channel_events'),
    );
  } finally {
    db.close();
  }
}

class _Diagnostics extends NoopDiagnosticReporter {
  final operations = <DiagnosticOperation>[];
  void Function()? onReport;

  @override
  void reportError(
    Object error,
    StackTrace? stackTrace, {
    required DiagnosticOperation operation,
  }) {
    operations.add(operation);
    onReport?.call();
  }
}

void main() {
  late Directory temp;
  late SavedMessageStore store;
  late _Diagnostics diagnostics;

  setUp(() async {
    temp = await Directory.systemTemp.createTemp('buzz-saved-message-test');
    diagnostics = _Diagnostics();
    store = SavedMessageStore(root: () async => temp, diagnostics: diagnostics);
  });

  tearDown(() async => temp.delete(recursive: true));

  test(
    'reopens the verified page and replaces it with a fresh result',
    () async {
      final original = _message(_channel, 'old message');
      final otherScope = _message(_otherChannel, 'other channel');
      final otherIdentity = _message(_channel, 'other identity');
      final tampered = NostrEvent.fromJson({
        ...original.toJson(),
        'content': 'tampered message',
      });
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [
        tampered,
        otherScope,
        original,
      ], relayAuthor: null);
      await store.save(store.capture(_otherIdentity, _channel), [
        otherIdentity,
      ], relayAuthor: null);
      final reopened = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
      );
      expect(await reopened.read(reopened.capture(_identity, _channel)), [
        original,
      ]);
      expect(await reopened.read(reopened.capture(_otherIdentity, _channel)), [
        otherIdentity,
      ]);
      expect(
        await reopened.read(reopened.capture(_otherCommunity, _channel)),
        isNull,
      );

      final fresh = _message(_channel, 'new message');
      await store.save(ticket, [fresh], relayAuthor: null);
      expect(await reopened.read(reopened.capture(_identity, _channel)), [
        fresh,
      ]);
      await store.save(ticket, [], relayAuthor: null);
      expect(
        await reopened.read(reopened.capture(_identity, _channel)),
        isNull,
      );
      expect(diagnostics.operations, isEmpty);
    },
  );

  test('evicts the least recently opened page within the budget', () async {
    final first = _message(_channel, 'first');
    final second = _message(_otherChannel, 'second');
    final third = _message(_thirdChannel, 'third');
    final capped = SavedMessageStore(
      root: () async => temp,
      diagnostics: diagnostics,
      payloadBudget: 900,
    );
    final firstPage = capped.capture(_identity, _channel);
    final secondPage = capped.capture(_identity, _otherChannel);
    final thirdPage = capped.capture(_identity, _thirdChannel);
    await capped.save(firstPage, [first], relayAuthor: null);
    await capped.save(secondPage, [second], relayAuthor: null);
    await capped.touch(firstPage); // Reopen first from the warm timeline.
    await capped.save(thirdPage, [third], relayAuthor: null);
    expect(await capped.read(secondPage), isNull);
    expect(await capped.read(firstPage), [first]);
    expect(await capped.read(thirdPage), [third]);
  });

  test(
    'relay authority changes discard pages verified under the old key',
    () async {
      final message = _message(_channel, 'message with replies');
      expect(await store.relayAuthor(_identity), isNull);
      final cached = store.capture(_identity, _channel);
      final other = store.capture(_identity, _otherChannel);
      final summary = NostrEvent.fromJson(
        signNostrEvent(
          kind: EventKind.channelThreadSummary,
          secretKey: _secret,
          content: '{"reply_count":1,"descendant_count":1}',
          createdAt: 1700000001,
          tags: [
            ['e', message.id],
            ['d', message.id],
            ['h', _channel.channelId],
          ],
        ).toMap(),
      );
      await store.save(cached, [message, summary], relayAuthor: summary.pubkey);
      expect(await store.read(cached), [message, summary]);
      // The saved key outlives the app session, for an offline relaunch.
      final relaunched = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
      );
      expect(await relaunched.relayAuthor(_identity), summary.pubkey);
      expect(await relaunched.relayAuthor(_otherIdentity), isNull);
      // A save without a key keeps the one already saved.
      await store.save(other, [message], relayAuthor: null);
      expect(await store.relayAuthor(_identity), summary.pubkey);

      final newAuthor = derivePublicKeyHex(
        '0000000000000000000000000000000000000000000000000000000000000002',
      );
      final newMessage = _message(_otherChannel, 'after rotation');
      await store.save(other, [newMessage], relayAuthor: newAuthor);
      expect(await store.read(cached), isNull);
      expect(await store.read(other), [newMessage]);
      expect(await store.relayAuthor(_identity), newAuthor);

      // Removing the identity removes its key, including a read in flight.
      final pending = store.relayAuthor(_identity);
      await store.removeScope(_identity);
      expect(await pending, isNull);
      expect(await store.relayAuthor(_identity), isNull);
    },
  );

  test(
    'scope removal retires a queued writer and preserves other identities',
    () async {
      final root = Completer<Directory>();
      final started = Completer<void>();
      final waiting = SavedMessageStore(
        root: () {
          if (!started.isCompleted) started.complete();
          return root.future;
        },
        diagnostics: diagnostics,
      );
      final ticket = waiting.capture(_identity, _channel);
      final other = waiting.capture(_otherIdentity, _channel);
      final otherEvent = _message(_channel, 'other identity');
      final write = waiting.save(ticket, [
        _message(_channel, 'old'),
      ], relayAuthor: null);
      await started.future;
      final removed = waiting.removeScope(_identity);
      root.complete(temp);
      await Future.wait([write, removed]);
      await waiting.save(ticket, [
        _message(_channel, 'late'),
      ], relayAuthor: null);
      await waiting.save(other, [otherEvent], relayAuthor: null);
      expect(await waiting.read(waiting.capture(_identity, _channel)), isNull);
      expect(await waiting.read(other), [otherEvent]);
      expect(diagnostics.operations, isEmpty);
    },
  );

  test(
    'channel retirement purges all its windows and refuses retired tickets',
    () async {
      final page = store.capture(_identity, _channel);
      final thread = store.capture(_identity, (
        channelId: _channel.channelId,
        rootId: 'root',
      ));
      final other = store.capture(_identity, _otherChannel);
      final sameChannel = _message(_channel, 'channel body');
      final differentChannel = _message(_otherChannel, 'retained');
      await store.save(page, [sameChannel], relayAuthor: null);
      await store.save(thread, [sameChannel], relayAuthor: null);
      await store.save(other, [differentChannel], relayAuthor: null);
      await store.removeChannel(_identity, _channel.channelId);
      await store.save(page, [sameChannel], relayAuthor: null);
      expect(await store.read(store.capture(_identity, _channel)), isNull);
      expect(
        await store.read(
          store.capture(_identity, (
            channelId: _channel.channelId,
            rootId: 'root',
          )),
        ),
        isNull,
      );
      expect(await store.read(other), [differentChannel]);
      expect(diagnostics.operations, isEmpty);
    },
  );

  test('coalesces live removals while retaining other saved rows', () async {
    var rootReads = 0;
    final cache = SavedMessageStore(
      root: () async {
        rootReads++;
        return temp;
      },
      diagnostics: diagnostics,
    );
    final original = cache.capture(_identity, _channel);
    final threadPage = (channelId: _channel.channelId, rootId: 'outer-root');
    final thread = cache.capture(_identity, threadPage);
    final first = _message(_channel, 'first removed row');
    final second = _message(_channel, 'second removed row');
    final retained = _message(_channel, 'unchanged');
    await cache.save(original, [first, second, retained], relayAuthor: null);
    await cache.save(thread, [first, second, retained], relayAuthor: null);
    final file = Directory(
      '${temp.path}/saved_messages',
    ).listSync().whereType<File>().single;
    expect(
      latin1.decode(file.readAsBytesSync()).contains(first.content),
      isTrue,
    );
    rootReads = 0;

    cache.removeChannelEvents(_identity, _channel.channelId, {first.id});
    cache.removeChannelEvents(_identity, _channel.channelId, {second.id});

    expect(cache.isCurrent(original), isFalse);
    expect(cache.isCurrent(thread), isFalse);
    expect(await cache.read(cache.capture(_identity, threadPage)), [retained]);
    expect(
      latin1.decode(file.readAsBytesSync()).contains(first.content),
      isFalse,
      reason: 'Deleted content must not survive in the database file.',
    );
    expect(File('${file.path}-journal').existsSync(), isFalse);
    expect(rootReads, 2); // One removal batch and one read.
    expect(diagnostics.operations, isEmpty);
  });

  test('evicts old pages and retries a write at the physical cap', () async {
    const pageLimit = 24;
    final cache = SavedMessageStore(
      root: () async => temp,
      diagnostics: diagnostics,
      databasePageLimit: pageLimit,
    );
    final tickets = <SavedMessageTicket>[];
    for (var channel = 0; channel < 16; channel++) {
      final page = (channelId: 'capacity-channel-$channel', rootId: '');
      final ticket = cache.capture(_identity, page);
      tickets.add(ticket);
      final events = [
        for (var row = 0; row < 4; row++) _message(page, '$row ${'x' * 1500}'),
      ];
      await cache.save(ticket, events, relayAuthor: null);
      expect(await cache.read(ticket), events, reason: 'channel $channel');
    }

    expect(await cache.read(tickets.first), isNull);
    expect(await cache.read(tickets.last), isNotEmpty);
    expect(diagnostics.operations, isEmpty);
    final file = Directory(
      '${temp.path}/saved_messages',
    ).listSync().whereType<File>().single;
    expect(file.lengthSync(), lessThanOrEqualTo(pageLimit * 4096));
    final db = sqlite3.open(file.path, mode: OpenMode.readOnly);
    try {
      expect(db.select('PRAGMA journal_mode').single.values.single, 'delete');
    } finally {
      db.close();
    }
  });

  test('returns a readable page when its recency update fails', () async {
    final ticket = store.capture(_identity, _channel);
    final message = _message(_channel, 'still available offline');
    await store.save(ticket, [message], relayAuthor: null);
    final file = Directory(
      '${temp.path}/saved_messages',
    ).listSync().whereType<File>().single;
    final db = sqlite3.open(file.path);
    try {
      db.execute('''
        CREATE TRIGGER fail_recency_update BEFORE UPDATE OF opened_at ON pages
        BEGIN
          SELECT RAISE(ABORT, 'recency update failed');
        END;
      ''');
    } finally {
      db.close();
    }

    expect(await store.read(ticket), [message]);
    expect(diagnostics.operations, [DiagnosticOperation.storedData]);
  });

  for (final threadPage in [false, true]) {
    test(
      'prunes a full cache without discarding other pages (thread: $threadPage)',
      () async {
        final page = (
          channelId: _channel.channelId,
          rootId: threadPage ? 'thread' : '',
        );
        final target = _message(page, 'pruned message');
        final keep = _message(_otherChannel, 'unrelated page');
        if (threadPage) {
          await store.save(store.capture(_identity, _thirdChannel), [
            _message(_thirdChannel, 'x' * 48000),
          ], relayAuthor: null);
        }
        await store.save(store.capture(_identity, page), [
          target,
        ], relayAuthor: null);
        await store.save(store.capture(_identity, _otherChannel), [
          keep,
        ], relayAuthor: null);
        final file = Directory(
          '${temp.path}/saved_messages',
        ).listSync().whereType<File>().single;
        final db = sqlite3.open(file.path, mode: OpenMode.readOnly);
        late final int pageLimit;
        try {
          expect(db.select('PRAGMA freelist_count').single.values.single, 0);
          pageLimit =
              db.select('PRAGMA page_count').single.values.single as int;
        } finally {
          db.close();
        }
        final full = SavedMessageStore(
          root: () async => temp,
          diagnostics: diagnostics,
          databasePageLimit: pageLimit,
        );
        full.removeChannelEvents(_identity, page.channelId, {
          target.id,
        }, edited: true);
        expect(await full.read(full.capture(_identity, page)), isNull);
        expect(await full.read(full.capture(_identity, _otherChannel)), [keep]);
        if (threadPage) {
          expect(
            (await full.inspectThread(full.capture(_identity, page)))?.pruned,
            {target.id: true},
          );
          expect(
            await full.read(full.capture(_identity, _thirdChannel)),
            isNull,
          );
        }
        expect(diagnostics.operations, isEmpty);
        expect(file.lengthSync(), lessThanOrEqualTo(pageLimit * 4096));
      },
    );
  }

  test('omits a page that cannot fit its verified relay events', () async {
    final ticket = store.capture(_identity, _channel);
    final message = _message(_channel, 'saved history');
    await store.save(ticket, [message], relayAuthor: null);
    expect(await store.read(ticket), [message]);

    final rows = [
      for (var index = 0; index < 20; index++)
        _message(_channel, '$index ${'x' * (100 * 1024)}'),
    ];
    final edit = _message(
      _channel,
      'x' * (100 * 1024),
      kind: EventKind.streamMessageEdit,
      target: message.id,
    );
    await store.save(ticket, [message, ...rows, edit], relayAuthor: null);
    expect(await store.read(ticket), isNull);
  });

  test('discards the cache when a targeted SQL removal fails', () async {
    final page = store.capture(_identity, _channel);
    final message = _message(_channel, 'must be removed');
    await store.save(page, [message], relayAuthor: null);
    final file = Directory(
      '${temp.path}/saved_messages',
    ).listSync().whereType<File>().single;
    final db = sqlite3.open(file.path);
    try {
      db.execute('''
        CREATE TRIGGER fail_removal BEFORE DELETE ON page_events BEGIN
          SELECT RAISE(ABORT, 'deletion failed');
        END;
      ''');
    } finally {
      db.close();
    }
    final marker = File('${temp.path}/saved_message_purge');
    var markerWasPending = false;
    diagnostics.onReport = () => markerWasPending = marker.existsSync();

    store.removeChannelEvents(_identity, _channel.channelId, {message.id});

    expect(await store.read(store.capture(_identity, _channel)), isNull);
    expect(file.existsSync(), isFalse);
    expect(markerWasPending, isTrue);
    expect(marker.existsSync(), isFalse);
    expect(diagnostics.operations, [DiagnosticOperation.storedData]);
  });

  test('rebuilds after a purge was interrupted', () async {
    final ticket = store.capture(_identity, _channel);
    final other = store.capture(_otherIdentity, _channel);
    final original = _message(_channel, 'original page');
    await store.save(ticket, [original], relayAuthor: null);
    await store.save(other, [original], relayAuthor: null);

    final support = await Directory('${temp.path}/support').create();
    final marker = File('${support.path}/saved_message_purge');
    await marker.writeAsString('pending');
    final restarted = SavedMessageStore(
      root: () async => temp,
      purgeRoot: () async => support,
      diagnostics: diagnostics,
    );
    final page = restarted.capture(_identity, _channel);
    expect(await restarted.read(page), isNull);
    expect(marker.existsSync(), isTrue);

    final fresh = _message(_channel, 'fresh relay result');
    await restarted.save(page, [fresh], relayAuthor: null);
    expect(await restarted.read(page), [fresh]);
    expect(
      await restarted.read(restarted.capture(_otherIdentity, _channel)),
      isNull,
    );
    expect(marker.existsSync(), isFalse);
    expect(diagnostics.operations, isEmpty);
  });

  test('keeps the restart marker until both queued purges finish', () async {
    final first = Completer<void>();
    final second = Completer<void>();
    final secondStarted = Completer<void>();
    var opens = 0;
    final queued = SavedMessageStore(
      root: () async {
        switch (++opens) {
          case 1:
            await first.future;
          case 2:
            secondStarted.complete();
            await second.future;
        }
        return temp;
      },
      purgeRoot: () async => temp,
      diagnostics: diagnostics,
    );
    final marker = File('${temp.path}/saved_message_purge');
    try {
      await queued.removeChannel(
        _identity,
        _channel.channelId,
        deferDisk: true,
      );
      await queued.removeChannel(
        _identity,
        _otherChannel.channelId,
        deferDisk: true,
      );
      expect(marker.existsSync(), isTrue);
      first.complete();
      await secondStarted.future;
      expect(marker.existsSync(), isTrue);
    } finally {
      if (!first.isCompleted) first.complete();
      second.complete();
      await queued.read(queued.capture(_identity, _channel));
    }
    expect(marker.existsSync(), isFalse);
  });

  test(
    'discards an unreadable or incompatible file and refills on the next save',
    () async {
      final ticket = store.capture(_identity, _channel);
      final message = _message(_channel, 'refill');
      await store.save(ticket, [message], relayAuthor: null);
      final file = Directory(
        '${temp.path}/saved_messages',
      ).listSync().whereType<File>().single;
      final database = sqlite3.open(file.path);
      database.execute('PRAGMA user_version = 1');
      database.close();
      expect(await store.read(ticket), isNull);
      expect(file.existsSync(), isFalse);

      await file.writeAsString('broken cache');
      expect(await store.read(ticket), isNull);
      expect(file.existsSync(), isFalse);
      expect(diagnostics.operations, [
        DiagnosticOperation.storedData,
        DiagnosticOperation.storedData,
      ]);

      await store.save(ticket, [message], relayAuthor: null);
      expect(await store.read(ticket), [message]);
    },
  );

  group('merging a catch-up window', () {
    test('does not reopen the page it extends', () async {
      final capped = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
        payloadBudget: 1300,
      );
      final first = _message(_channel, 'first', createdAt: 1700000001);
      final second = _message(_otherChannel, 'second', createdAt: 1700000001);
      final fresh = _message(_channel, 'fresh', createdAt: 1700000002);
      final firstPage = capped.capture(_identity, _channel);
      final secondPage = capped.capture(_identity, _otherChannel);
      await capped.save(firstPage, [first], relayAuthor: null);
      await capped.save(secondPage, [second], relayAuthor: null);

      await capped.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700000002, events: [fresh]),
      });
      expect(capped.isCurrent(firstPage), isTrue);

      // Reading the page would reopen it, so the next save shows its recency:
      // the merge left the extended first page the least recently opened.
      final third = _message(_thirdChannel, 'third', createdAt: 1700000001);
      final tight = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
        payloadBudget: 1300,
      );
      await tight.save(tight.capture(_identity, _thirdChannel), [
        third,
      ], relayAuthor: null);
      expect(await tight.read(tight.capture(_identity, _channel)), isNull);
      expect(await tight.read(tight.capture(_identity, _otherChannel)), [
        second,
      ]);
      expect(diagnostics.operations, isEmpty);
    });

    test('keeps as many rows as the page held', () async {
      final rows = [
        for (
          var index = 0;
          index < SavedMessageStore.maxPageEvents - 1;
          index++
        )
          _message(_channel, 'saved $index', createdAt: 1700000000 + index),
      ];
      final newer = [
        for (var index = 0; index < 5; index++)
          _message(_channel, 'new $index', createdAt: 1700002100 + index),
      ];
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, rows, relayAuthor: null);
      expect(await store.read(ticket), hasLength(rows.length));

      await store.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700002100, events: newer),
      });
      final ids = (await store.read(ticket))!.map((e) => e.id).toSet();
      expect(ids, hasLength(rows.length), reason: 'as many rows as it held');
      expect(ids.containsAll(newer.map((e) => e.id)), isTrue);
      expect(ids.contains(rows.first.id), isFalse);
      expect(ids.contains(rows.last.id), isTrue);
    });

    test('reads a gap past an edit a lagging history save cleared', () async {
      final anchor = _message(_channel, 'anchor', createdAt: 1700000000);
      final edited = _message(_channel, 'before edit', createdAt: 1700000001);
      final later = _message(_channel, 'new post', createdAt: 1700000002);
      await store.save(store.capture(_identity, _channel), [
        anchor,
      ], relayAuthor: null);
      store.removeChannelEvents(_identity, _channel.channelId, {
        edited.id,
      }, edited: true);
      // History fetched before the edit lands after it, clearing the record.
      await store.save(store.capture(_identity, _channel), [
        anchor,
      ], relayAuthor: null);
      expect(_channelRecords(temp), (tracked: 1, pruned: 0));

      await store.mergeCatchUp(_identity, {
        _channel.channelId: (
          coveredFrom: 1700000000,
          events: [anchor, edited, later],
        ),
      });
      final page = await store.readPage(store.capture(_identity, _channel));
      expect(page?.events, [anchor, later]);
      expect(page?.gapless, isFalse);
    });

    test('does not cover a window whose only new message was edited', () async {
      final anchor = _message(_channel, 'anchor', createdAt: 1700000000);
      final edited = _message(_channel, 'before edit', createdAt: 1700000001);
      await store.save(store.capture(_identity, _channel), [
        anchor,
      ], relayAuthor: null);
      store.removeChannelEvents(_identity, _channel.channelId, {
        edited.id,
      }, edited: true);
      // History fetched before the edit lands after it, clearing the record.
      await store.save(store.capture(_identity, _channel), [
        anchor,
      ], relayAuthor: null);

      // Covering it would let the next window add rows past the edit.
      expect(
        await store.mergeCatchUp(_identity, {
          _channel.channelId: (
            coveredFrom: 1700000000,
            events: [anchor, edited],
          ),
        }),
        isEmpty,
      );
      final page = await store.readPage(store.capture(_identity, _channel));
      expect(page?.events, [anchor]);
      expect(page?.gapless, isTrue);
    });

    test('leaves a channel without a page, or a gap, alone', () async {
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [saved], relayAuthor: null);
      final later = _message(_channel, 'later', createdAt: 1700000100);

      await store.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700000050, events: [later]),
        _otherChannel.channelId: (
          coveredFrom: 1700000000,
          events: [_message(_otherChannel, 'new', createdAt: 1700000100)],
        ),
      });
      expect(await store.read(ticket), [saved]);
      expect(await store.read(store.capture(_identity, _otherChannel)), isNull);
    });

    test('does not resurrect a channel removed while it runs', () async {
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [saved], relayAuthor: null);
      final fresh = _message(_channel, 'fresh', createdAt: 1700000001);

      final merging = store.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700000001, events: [fresh]),
      });
      final removing = store.removeChannel(_identity, _channel.channelId);
      await Future.wait([merging, removing]);
      expect(await store.read(store.capture(_identity, _channel)), isNull);
      expect(diagnostics.operations, isEmpty);
    });

    test('grows a short page to the channel window at most', () async {
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [saved], relayAuthor: null);
      final window = [
        for (var index = 0; index < 60; index++)
          _message(_channel, 'new $index', createdAt: 1700000001 + index),
      ];

      expect(
        await store.mergeCatchUp(_identity, {
          _channel.channelId: (coveredFrom: 1700000001, events: window),
        }),
        {_channel.channelId},
      );
      expect(
        (await store.read(ticket))!.map((e) => e.id),
        window
            .sublist(window.length - SavedMessageStore.mergedPageRows)
            .map((e) => e.id),
      );
    });

    test('never brings back a message an edit or deletion removed', () async {
      final edited = _message(
        _channel,
        'before the edit',
        createdAt: 1700000000,
      );
      final deleted = _message(_channel, 'deleted', createdAt: 1700000001);
      final kept = _message(_channel, 'kept', createdAt: 1700000002);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [edited, deleted, kept], relayAuthor: null);
      store
        ..removeChannelEvents(_identity, _channel.channelId, {
          edited.id,
        }, edited: true)
        ..removeChannelEvents(_identity, _channel.channelId, {deleted.id});
      expect(await store.read(store.capture(_identity, _channel)), [kept]);

      // The catch-up's window still holds the originals, as the relay
      // returns them, and a message as new as the page's newest.
      final fresh = _message(_channel, 'fresh', createdAt: 1700000003);
      final window = [edited, deleted, kept, fresh];
      await store.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700000000, events: window),
      });
      final merged = await store.readPage(store.capture(_identity, _channel));
      expect(merged?.events, [kept, fresh]);
      expect(merged?.gapless, isFalse);

      // After a relaunch the store no longer remembers the edit.
      final relaunched = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
      );
      final later = _message(_channel, 'later', createdAt: 1700000004);
      await relaunched.mergeCatchUp(_identity, {
        _channel.channelId: (
          coveredFrom: 1700000000,
          events: [...window, later],
        ),
      });
      final page = await relaunched.readPage(
        relaunched.capture(_identity, _channel),
      );
      expect(page?.events, [kept, fresh, later]);
      expect(page?.gapless, isFalse);
      expect(diagnostics.operations, isEmpty);
    });

    test('leaves a page an earlier build saved as it is', () async {
      final read = _message(_channel, 'read', createdAt: 1700000000);
      final edited = _message(_channel, 'tpyo', createdAt: 1700000001);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [read, edited], relayAuthor: null);
      // A build without the records saved the page and removed the edited
      // message without a trace.
      final file = Directory(
        '${temp.path}/saved_messages',
      ).listSync().whereType<File>().single;
      final db = sqlite3.open(file.path);
      try {
        db.execute('DROP TABLE tracked_channel_pages');
        db.execute('DROP TABLE pruned_channel_events');
      } finally {
        db.close();
      }
      store.removeChannelEvents(_identity, _channel.channelId, {
        edited.id,
      }, edited: true);
      final earlier = await store.readPage(store.capture(_identity, _channel));
      expect(earlier?.events, [read]);
      expect(earlier?.gapless, isTrue);

      final relaunched = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
      );
      final later = _message(_channel, 'later', createdAt: 1700000002);
      final window = (coveredFrom: 1700000001, events: [edited, later]);
      expect(
        await relaunched.mergeCatchUp(_identity, {_channel.channelId: window}),
        isEmpty,
      );
      expect(await relaunched.read(relaunched.capture(_identity, _channel)), [
        read,
      ]);

      // Saving it from history again lets catch-ups extend it.
      await relaunched.save(relaunched.capture(_identity, _channel), [
        read,
      ], relayAuthor: null);
      expect(
        await relaunched.mergeCatchUp(_identity, {
          _channel.channelId: (coveredFrom: 1700000001, events: [later]),
        }),
        {_channel.channelId},
      );
      expect(await relaunched.read(relaunched.capture(_identity, _channel)), [
        read,
        later,
      ]);
    });

    test('adds a message in the second of the newest saved one', () async {
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final same = _message(_channel, 'same second', createdAt: 1700000000);
      final later = _message(_channel, 'later', createdAt: 1700000001);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [saved], relayAuthor: null);

      expect(
        await store.mergeCatchUp(_identity, {
          _channel.channelId: (
            coveredFrom: 1700000000,
            events: [saved, same, later],
          ),
        }),
        {_channel.channelId},
      );
      expect((await store.read(ticket))!.map((e) => e.id).toSet(), {
        saved.id,
        same.id,
        later.id,
      });
    });

    test('adds a message that reached the relay after newer ones', () async {
      final old = [
        for (var i = 0; i < 3; i++)
          _message(_channel, 'old $i', createdAt: 1700000000 + i),
      ];
      final first = _message(_channel, 'first', createdAt: 1700000060);
      final late = _message(_channel, 'late', createdAt: 1700000030);
      final next = _message(_channel, 'next', createdAt: 1700000100);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, old, relayAuthor: null);
      await store.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700000001, events: [first]),
      });

      expect(
        await store.mergeCatchUp(_identity, {
          _channel.channelId: (
            coveredFrom: 1700000001,
            events: [first, late, next],
          ),
        }),
        {_channel.channelId},
      );
      // The timeline orders the rows, so only the set matters.
      expect((await store.read(ticket))!.map((e) => e.id).toSet(), {
        for (final e in [...old, first, late, next]) e.id,
      });
    });

    test('keeps the newest valid rows when one fails verification', () async {
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [saved], relayAuthor: null);
      final valid = [
        for (var i = 1; i <= SavedMessageStore.mergedPageRows; i++)
          _message(_channel, 'new $i', createdAt: 1700000000 + i),
      ];
      final forged = NostrEvent.fromJson({
        ..._message(_channel, 'forged', createdAt: 1700000100).toJson(),
        'content': 'tampered',
      });

      await store.mergeCatchUp(_identity, {
        _channel.channelId: (
          coveredFrom: 1700000001,
          events: [...valid, forged],
        ),
      });
      expect(await store.read(ticket), valid);
    });

    test('looks past a batch where no row verifies', () async {
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [saved], relayAuthor: null);
      final oldValid = _message(_channel, 'old valid', createdAt: 1700000001);
      final forged = [
        for (var i = 0; i < 120; i++)
          NostrEvent.fromJson({
            ..._message(
              _channel,
              'forged $i',
              createdAt: 1700000002 + i,
            ).toJson(),
            'content': 'tampered $i',
          }),
      ];
      final newValid = _message(_channel, 'new valid', createdAt: 1700000200);

      await store.mergeCatchUp(_identity, {
        _channel.channelId: (
          coveredFrom: 1700000001,
          events: [oldValid, ...forged, newValid],
        ),
      });
      expect(await store.read(ticket), [saved, oldValid, newValid]);
    });

    test('keeps out an edited newest message after a relaunch', () async {
      final read = _message(_channel, 'read', createdAt: 1700000000);
      final edited = _message(_channel, 'tpyo', createdAt: 1700000001);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [read, edited], relayAuthor: null);
      store.removeChannelEvents(_identity, _channel.channelId, {
        edited.id,
      }, edited: true);
      expect(await store.read(store.capture(_identity, _channel)), [read]);

      // The page's newest message is older than the edited one again, so
      // only the durable record keeps the original out.
      final relaunched = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
      );
      final later = _message(_channel, 'later', createdAt: 1700000002);
      await relaunched.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700000001, events: [edited, later]),
      });
      final page = await relaunched.readPage(
        relaunched.capture(_identity, _channel),
      );
      expect(page?.events, [read, later]);
      expect(page?.gapless, isFalse);
      expect(diagnostics.operations, isEmpty);
    });

    test('skips a merge that would evict a page opened since', () async {
      final capped = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
        payloadBudget: 900,
      );
      final first = _message(_channel, 'first', createdAt: 1700000000);
      final second = _message(_otherChannel, 'second', createdAt: 1700000000);
      final firstPage = capped.capture(_identity, _channel);
      final secondPage = capped.capture(_identity, _otherChannel);
      await capped.save(firstPage, [first], relayAuthor: null);
      await capped.save(secondPage, [second], relayAuthor: null);
      final fresh = _message(_channel, 'fresh', createdAt: 1700000001);

      expect(
        await capped.mergeCatchUp(_identity, {
          _channel.channelId: (coveredFrom: 1700000001, events: [fresh]),
        }),
        isEmpty,
      );
      expect(await capped.read(secondPage), [second]);
      expect(await capped.read(firstPage), [first]);
      expect(diagnostics.operations, isEmpty);
    });

    test('keeps a page whose newest rows are too large to verify', () async {
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [saved], relayAuthor: null);
      final older = [
        for (var index = 0; index < 26; index++)
          _message(_channel, 'small $index', createdAt: 1700000001 + index),
      ];
      final huge = [
        for (var index = 0; index < 25; index++)
          _message(
            _channel,
            '$index ${'x' * (100 * 1024)}',
            createdAt: 1700000027 + index,
          ),
      ];

      expect(
        await store.mergeCatchUp(_identity, {
          _channel.channelId: (
            coveredFrom: 1700000001,
            events: [...older, ...huge],
          ),
        }),
        isEmpty,
      );
      expect(await store.read(ticket), [saved]);
    });

    test('stops tracking a page once its last row is removed', () async {
      final only = _message(_channel, 'only', createdAt: 1700000000);
      await store.save(store.capture(_identity, _channel), [
        only,
      ], relayAuthor: null);
      final later = _message(_channel, 'later', createdAt: 1700000001);
      await store.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700000000, events: [later]),
      });
      store.removeChannelEvents(_identity, _channel.channelId, {only.id});
      store.removeChannelEvents(_identity, _channel.channelId, {later.id});
      expect(await store.read(store.capture(_identity, _channel)), isNull);
      expect(_channelRecords(temp), (tracked: 0, pruned: 0));
      final file = Directory(
        '${temp.path}/saved_messages',
      ).listSync().whereType<File>().single;
      final db = sqlite3.open(file.path, mode: OpenMode.readOnly);
      try {
        expect(db.select('SELECT 1 FROM extended_channel_pages'), isEmpty);
      } finally {
        db.close();
      }
    });

    test('forgets the records when a history save writes nothing', () async {
      final kept = _message(_channel, 'kept', createdAt: 1700000000);
      final deleted = _message(_channel, 'deleted', createdAt: 1700000001);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [kept, deleted], relayAuthor: null);
      store.removeChannelEvents(_identity, _channel.channelId, {deleted.id});
      expect(await store.read(store.capture(_identity, _channel)), [kept]);
      expect(_channelRecords(temp), (tracked: 1, pruned: 1));

      await store.save(
        store.capture(_identity, _channel),
        const [],
        relayAuthor: null,
      );
      expect(_channelRecords(temp), (tracked: 0, pruned: 0));
    });

    test(
      'reads a page gapless unless a catch-up extended it past a gap',
      () async {
        final kept = _message(_channel, 'kept', createdAt: 1700000000);
        final edited = _message(_channel, 'edited', createdAt: 1700000001);
        final newest = _message(_channel, 'newest', createdAt: 1700000002);
        Future<({List<NostrEvent> events, bool gapless, bool extended})?>
        read() => store.readPage(store.capture(_identity, _channel));
        await store.save(store.capture(_identity, _channel), [
          kept,
          edited,
          newest,
        ], relayAuthor: null);
        expect((await read())?.gapless, isTrue);

        // History saved every row the page has, so a removal leaves no hole.
        store
          ..removeChannelEvents(_identity, _channel.channelId, {
            edited.id,
          }, edited: true)
          ..removeChannelEvents(_identity, _channel.channelId, {'not-on-page'});
        final cut = await read();
        expect(cut?.events, [kept, newest]);
        expect(cut?.gapless, isTrue);

        final fresh = _message(_channel, 'fresh', createdAt: 1700000003);
        await store.mergeCatchUp(_identity, {
          _channel.channelId: (coveredFrom: 1700000002, events: [fresh]),
        });
        final extended = await read();
        expect(extended?.events, [kept, newest, fresh]);
        expect(extended?.gapless, isFalse);

        await store.save(store.capture(_identity, _channel), [
          kept,
          newest,
          fresh,
        ], relayAuthor: null);
        expect((await read())?.gapless, isTrue);
        final later = _message(_channel, 'later', createdAt: 1700000004);
        await store.mergeCatchUp(_identity, {
          _channel.channelId: (coveredFrom: 1700000003, events: [later]),
        });
        expect((await read())?.gapless, isTrue);
      },
    );

    test(
      'tracks a page that a full cache from an older version saves',
      () async {
        const pageLimit = 24;
        final cache = SavedMessageStore(
          root: () async => temp,
          diagnostics: diagnostics,
          databasePageLimit: pageLimit,
        );
        final old = cache.capture(_identity, _otherChannel);
        await cache.save(old, [
          _message(_otherChannel, 'old', createdAt: 1700000000),
        ], relayAuthor: null);
        final file = Directory(
          '${temp.path}/saved_messages',
        ).listSync().whereType<File>().single;
        final db = sqlite3.open(file.path);
        try {
          // An older version kept no page records, and filled the file.
          db.execute('''
          DROP TABLE tracked_channel_pages;
          DROP TABLE pruned_channel_events;
          UPDATE pages SET opened_at = 0;
          PRAGMA max_page_count = $pageLimit;
        ''');
          for (var row = 0; ; row++) {
            try {
              db.execute('INSERT INTO events VALUES (?, ?)', [
                'filler-$row',
                'x' * 1500,
              ]);
              db.execute("INSERT INTO page_events VALUES (?, '', ?, ?)", [
                _otherChannel.channelId,
                row + 1,
                'filler-$row',
              ]);
            } on SqliteException {
              break;
            }
          }
        } finally {
          db.close();
        }

        final ticket = cache.capture(_identity, _channel);
        final saved = [_message(_channel, 'saved', createdAt: 1700000000)];
        await cache.save(ticket, saved, relayAuthor: null);
        final page = await cache.readPage(cache.capture(_identity, _channel));
        expect(page?.events, saved);
        expect(page?.gapless, isTrue);
        expect(diagnostics.operations, isEmpty);
      },
    );

    test('never evicts a page to record removed messages', () async {
      const pageLimit = 24;
      final cache = SavedMessageStore(
        root: () async => temp,
        diagnostics: diagnostics,
        databasePageLimit: pageLimit,
      );
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final first = cache.capture(_identity, _channel);
      await cache.save(first, [saved], relayAuthor: null);
      final other = [
        for (var row = 0; row < 6; row++)
          _message(_otherChannel, '$row ${'x' * 1500}'),
      ];
      final second = cache.capture(_identity, _otherChannel);
      await cache.save(second, other, relayAuthor: null);

      cache.removeChannelEvents(_identity, _channel.channelId, {
        for (var index = 0; index < 200; index++)
          '${'0' * 60}${index.toString().padLeft(4, '0')}',
      });
      expect(await cache.read(cache.capture(_identity, _otherChannel)), other);
      expect(await cache.read(cache.capture(_identity, _channel)), [saved]);
      expect(_channelRecords(temp), (tracked: 1, pruned: 0));
      expect(diagnostics.operations, isEmpty);
    });

    test('keeps extending a full page cut within its oldest second', () async {
      for (final text in ['cut a', 'cut b', 'cut c', 'cut d']) {
        final rows = [
          for (var index = 0; index < SavedMessageStore.mergedPageRows; index++)
            _message(_channel, 'row $index', createdAt: 1700000000 + index),
        ];
        // History kept 50 rows, leaving out one that shares the oldest's
        // second. Its id decides which side of that row it sorts on.
        final cut = _message(_channel, text, createdAt: 1700000000);
        final tied = SavedMessageStore(
          root: () async => temp,
          diagnostics: diagnostics,
        );
        final ticket = tied.capture(_identity, _channel);
        await tied.save(ticket, rows, relayAuthor: null);
        for (var pass = 0; pass < 3; pass++) {
          expect(
            await tied.mergeCatchUp(_identity, {
              _channel.channelId: (
                coveredFrom: 1700000000,
                events: [cut, ...rows],
              ),
            }),
            {_channel.channelId},
            reason: '$text, pass $pass',
          );
        }
        // A cut row that sorts after the oldest takes its place once.
        final ids = (await tied.read(ticket))!.map((e) => e.id).toSet();
        expect(ids, hasLength(rows.length));
        expect(ids.containsAll(rows.skip(1).map((e) => e.id)), isTrue);
        await tied.removeChannel(_identity, _channel.channelId);
      }
    });

    test('leaves a page it cannot fit untouched', () async {
      final saved = _message(_channel, 'saved', createdAt: 1700000000);
      final ticket = store.capture(_identity, _channel);
      await store.save(ticket, [saved], relayAuthor: null);
      final huge = [
        for (var index = 0; index < 25; index++)
          _message(
            _channel,
            '$index ${'x' * (100 * 1024)}',
            createdAt: 1700000001 + index,
          ),
      ];

      await store.mergeCatchUp(_identity, {
        _channel.channelId: (coveredFrom: 1700000001, events: huge),
      });
      expect(await store.read(ticket), [saved]);
    });
  });
}
