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
);

/// A relay list the test moves by hand.
class _Channels extends ChannelsNotifier {
  int refreshes = 0;

  @override
  Future<List<Channel>> build() async => [_channel()];

  @override
  Future<void> refresh({bool fetchDirectory = false}) async => refreshes++;
}

class _RelayConfig extends RelayConfigNotifier {
  @override
  RelayConfig build() => const RelayConfig(baseUrl: 'wss://a', nsec: null);
}

void main() {
  late ProviderContainer container;
  late _Channels channels;

  void start(FakeAsync async) {
    channels = _Channels();
    container = ProviderContainer(
      overrides: [
        channelsProvider.overrideWith(() => channels),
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

  test('an accepted edit moves into the relay list in the same step, and '
      'the list reloads', () {
    fakeAsync((async) {
      start(async);
      final shownNames = <String?>[];
      container.listen(
        listedChannelsProvider,
        (_, next) => shownNames.add(
          next.value?.where((c) => c.id == _id).firstOrNull?.name,
        ),
      );
      final write = Completer<void>();
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.details(name: 'renamed'),
          () => write.future,
        ),
      );
      expect(shown()!.name, 'renamed');
      write.complete();
      async.flushMicrotasks();
      expect(container.read(pendingChannelEditsProvider), isEmpty);
      expect(container.read(channelsProvider).value!.single.name, 'renamed');
      expect(shownNames, everyElement('renamed'));
      expect(channels.refreshes, 1);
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
      // Only the new scope's write reached the list.
      expect(channels.refreshes, 1);
      container.dispose();
    });
  });

  test('a rejected save keeps its text for the next editor', () {
    fakeAsync((async) {
      start(async);
      void keep() => edits().keepFailedDraft(_id, (
        name: 'general',
        description: 'draft',
      ), scope: edits().scope);
      keep();
      expect(edits().takeFailedDraft(_id)?.description, 'draft');
      expect(edits().takeFailedDraft(_id), isNull);

      // A later successful save of those fields, or a scope switch, clears it.
      keep();
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.details(name: 'renamed', description: 'saved'),
          () async {},
        ),
      );
      async.flushMicrotasks();
      expect(edits().takeFailedDraft(_id), isNull);
      keep();
      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'wss://b', nsec: null);
      async.flushMicrotasks();
      expect(edits().takeFailedDraft(_id), isNull);
      container.dispose();
    });
  });

  test('an accepted rename keeps a rejected description', () {
    fakeAsync((async) {
      start(async);
      edits().keepFailedDraft(_id, (
        name: null,
        description: 'draft',
      ), scope: edits().scope);
      unawaited(
        edits().run(
          _id,
          PendingChannelEdit.details(name: 'renamed'),
          () async {},
        ),
      );
      async.flushMicrotasks();
      expect(edits().takeFailedDraft(_id), (name: null, description: 'draft'));
      container.dispose();
    });
  });

  test('a save started before a scope switch keeps no text after it', () {
    fakeAsync((async) {
      start(async);
      final scope = edits().scope;
      container
          .read(relayConfigProvider.notifier)
          .update(baseUrl: 'wss://b', nsec: null);
      async.flushMicrotasks();
      edits().keepFailedDraft(_id, (
        name: null,
        description: 'typed under a',
      ), scope: scope);
      expect(edits().takeFailedDraft(_id), isNull);
      container.dispose();
    });
  });
}

// A valid key different from the test's default identity.
const _otherNsec =
    'nsec1vl029mgpspedva04g90vltkh6fvh240zqtv9k0t9af8935ke9laqsnlfe5';
