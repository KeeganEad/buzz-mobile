import 'dart:async';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/channels/pending_channel_edits.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _id = 'general';

Channel _channel({
  String name = 'general',
  String description = '',
  bool archived = false,
  int metadataAt = 100,
}) => Channel(
  id: _id,
  name: name,
  channelType: 'stream',
  visibility: 'open',
  description: description,
  createdBy: 'owner',
  createdAt: DateTime.utc(2026),
  memberCount: 1,
  isMember: true,
  archivedAt: archived ? DateTime.utc(2026, 2) : null,
  metadataAt: DateTime.fromMillisecondsSinceEpoch(
    metadataAt * 1000,
    isUtc: true,
  ),
);

/// A relay list the test moves by hand. Confirmation fetches answer with
/// [fresh], or fail when it is null.
class _Channels extends ChannelsNotifier {
  List<Channel> initial = [_channel()];
  List<Channel>? fresh;
  int freshReads = 0;

  @override
  Future<List<Channel>> build() async => initial;

  void show(List<Channel> channels) => state = AsyncData(channels);

  @override
  Future<void> refresh({bool fetchDirectory = false}) async {}

  @override
  Future<List<Channel>> fetchFresh({
    bool fetchDirectory = false,
    bool fetchLastMessage = true,
  }) async {
    freshReads++;
    final channels = fresh;
    if (channels == null) throw StateError('read refused');
    show(channels);
    return channels;
  }
}

class _RelayConfig extends RelayConfigNotifier {
  @override
  RelayConfig build() => const RelayConfig(baseUrl: 'wss://a', nsec: null);
}

class _Session extends RelaySessionNotifier {
  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  void set(SessionStatus status) => state = SessionState(status: status);
}

void main() {
  late ProviderContainer container;
  late _Channels channels;
  late _Session session;

  void start(FakeAsync async) {
    channels = _Channels();
    session = _Session();
    container = ProviderContainer(
      overrides: [
        channelsProvider.overrideWith(() => channels),
        relaySessionProvider.overrideWith(() => session),
        relayConfigProvider.overrideWith(_RelayConfig.new),
      ],
    );
    container.listen(listedChannelsProvider, (_, _) {});
    async.flushMicrotasks();
  }

  Channel? shown() {
    final list = container.read(listedChannelsProvider).value!;
    return list.where((c) => c.id == _id).firstOrNull;
  }

  PendingChannelEdits edits() =>
      container.read(pendingChannelEditsProvider.notifier);

  test('an accepted archive stays hidden while the list still shows the '
      'old metadata, and leaves once the relay republishes it', () {
    fakeAsync((async) {
      start(async);
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.archive(archived: true),
          () async {},
        ),
      );
      async.flushMicrotasks();
      // The read after the write answered from a replica that lags.
      channels.show([_channel()]);
      async.flushMicrotasks();
      expect(shown()!.isArchived, isTrue);

      channels.show([_channel(archived: true, metadataAt: 101)]);
      async.flushMicrotasks();
      expect(container.read(pendingChannelEditsProvider), isEmpty);
      expect(shown()!.isArchived, isTrue);
      container.dispose();
    });
  });

  test('newer relay metadata from another device replaces an accepted '
      'rename', () {
    fakeAsync((async) {
      start(async);
      unawaited(
        edits().run(_id, PendingChannelEdit.details(name: 'mine'), () async {}),
      );
      async.flushMicrotasks();
      expect(shown()!.name, 'mine');
      channels.show([_channel(name: 'theirs', metadataAt: 105)]);
      async.flushMicrotasks();
      expect(shown()!.name, 'theirs');
      container.dispose();
    });
  });

  test("an archive's own republish does not release its Undo", () {
    fakeAsync((async) {
      start(async);
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.archive(archived: true),
          () async {},
        ),
      );
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.archive(archived: false),
          () async {},
        ),
      );
      async.flushMicrotasks();
      expect(shown()!.isArchived, isFalse);

      // The archive's republish arrives before the Undo's.
      channels.show([_channel(archived: true, metadataAt: 101)]);
      async.flushMicrotasks();
      expect(shown()!.isArchived, isFalse);

      channels.show([_channel(metadataAt: 102)]);
      async.flushMicrotasks();
      expect(container.read(pendingChannelEditsProvider), isEmpty);
      expect(shown()!.isArchived, isFalse);
      container.dispose();
    });
  });

  test('a rejected write removes only its edit and propagates', () {
    fakeAsync((async) {
      start(async);
      Object? error;
      edits()
          .run(
            _id,
            PendingChannelEdit.details(name: 'renamed'),
            () async => throw StateError('restricted'),
          )
          .catchError((Object e) => error = e);
      expect(shown()!.name, 'renamed');
      async.flushMicrotasks();
      expect(error, isA<StateError>());
      expect(shown()!.name, 'general');
      container.dispose();
    });
  });

  test('the next write for a channel goes out once the previous write '
      'settles, without waiting for the list', () {
    fakeAsync((async) {
      start(async);
      final archive = Completer<void>();
      final order = <String>[];
      unawaited(
        edits().run(_id, PendingChannelEdit.archive(archived: true), () {
          order.add('archive');
          return archive.future;
        }),
      );
      unawaited(
        edits().run(_id, PendingChannelEdit.archive(archived: false), () async {
          order.add('undo');
        }),
      );
      async.flushMicrotasks();
      expect(order, ['archive']);
      archive.complete();
      async.flushMicrotasks();
      expect(order, ['archive', 'undo']);
      container.dispose();
    });
  });

  test('confirmation reads are capped, and a stale successful read releases '
      'nothing', () {
    fakeAsync((async) {
      start(async);
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.archive(archived: true),
          () async {},
        ),
      );
      async.flushMicrotasks();
      // Refused, then answered with the old metadata, then refused again.
      async.elapse(const Duration(seconds: 30));
      expect(channels.freshReads, 1);
      channels.fresh = [_channel()];
      async.elapse(const Duration(seconds: 60));
      expect(channels.freshReads, 2);
      expect(shown()!.isArchived, isTrue);
      channels.fresh = null;
      async.elapse(const Duration(minutes: 10));
      expect(channels.freshReads, 3);
      expect(shown()!.isArchived, isTrue);

      // A later refresh that shows the archive settles it.
      channels.show([_channel(archived: true, metadataAt: 101)]);
      async.flushMicrotasks();
      expect(container.read(pendingChannelEditsProvider), isEmpty);
      container.dispose();
    });
  });

  test('confirmation reads wait while offline and resume on reconnect', () {
    fakeAsync((async) {
      start(async);
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.archive(archived: true),
          () async {},
        ),
      );
      async.flushMicrotasks();
      session.set(SessionStatus.disconnected);
      async.elapse(const Duration(minutes: 10));
      expect(channels.freshReads, 0);

      session.set(SessionStatus.connected);
      channels.fresh = [_channel(archived: true, metadataAt: 101)];
      async.elapse(const Duration(seconds: 30));
      expect(channels.freshReads, 1);
      expect(container.read(pendingChannelEditsProvider), isEmpty);
      container.dispose();
    });
  });

  test('switching community or signer drops pending edits and queues', () {
    fakeAsync((async) {
      start(async);
      final held = Completer<void>();
      unawaited(
        edits()
            .run(
              _id,
              PendingChannelEdit.details(name: 'old scope'),
              () => held.future,
            )
            .catchError((Object _) {}),
      );
      var queuedSent = false;
      unawaited(
        edits()
            .run(
              _id,
              PendingChannelEdit.details(name: 'queued'),
              () async => queuedSent = true,
            )
            .catchError((Object _) {}),
      );
      async.flushMicrotasks();
      expect(shown()!.name, 'queued');

      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'wss://a', nsec: _otherNsec);
      async.flushMicrotasks();
      expect(container.read(pendingChannelEditsProvider), isEmpty);
      expect(shown()!.name, 'general');

      // A write in the new scope doesn't wait behind the old one.
      var sent = false;
      unawaited(
        edits().run(_id, PendingChannelEdit.details(name: 'new'), () async {
          sent = true;
        }),
      );
      async.flushMicrotasks();
      expect(sent, isTrue);

      // The old scope's write settling changes nothing, and the write queued
      // behind it is never sent.
      held.complete();
      async.flushMicrotasks();
      expect(queuedSent, isFalse);
      expect(shown()!.name, 'new');
      expect(container.read(pendingChannelEditsProvider)[_id], hasLength(1));
      container.dispose();
    });
  });

  test('a rejected save keeps its text for the next editor', () {
    fakeAsync((async) {
      start(async);
      edits().keepFailedDraft(_id, (name: 'general', description: 'draft'));
      expect(edits().takeFailedDraft(_id)?.description, 'draft');
      expect(edits().takeFailedDraft(_id), isNull);

      // A later successful save, or a scope switch, clears it.
      edits().keepFailedDraft(_id, (name: 'general', description: 'draft'));
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.details(description: 'saved'),
          () async {},
        ),
      );
      async.flushMicrotasks();
      expect(edits().takeFailedDraft(_id), isNull);
      edits().keepFailedDraft(_id, (name: 'general', description: 'draft'));
      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'wss://b', nsec: null);
      async.flushMicrotasks();
      expect(edits().takeFailedDraft(_id), isNull);
      container.dispose();
    });
  });
}

// A valid key different from the test's default identity.
const _otherNsec =
    'nsec1vl029mgpspedva04g90vltkh6fvh240zqtv9k0t9af8935ke9laqsnlfe5';
