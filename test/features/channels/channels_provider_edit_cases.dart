part of 'channels_provider_test.dart';

const _edited = 'edited';

/// Revision [at] of [_edited]'s kind:39000 metadata, with its own event id.
NostrEvent _revision(
  int at, {
  String name = 'old',
  bool archived = false,
  String? id,
}) {
  final event = _meta(
    id: _edited,
    name: name,
    createdAt: at,
    archived: archived,
  );
  return NostrEvent(
    id: id ?? 'meta-$_edited-$at',
    pubkey: event.pubkey,
    createdAt: at,
    kind: event.kind,
    tags: event.tags,
    content: event.content,
    sig: event.sig,
  );
}

void _confirmedEditCases() {
  group('shared channel values', () {
    late _FakeRelaySession session;
    late ProviderContainer container;

    ChannelsNotifier notifier() => container.read(channelsProvider.notifier);
    PendingChannelEdits edits() =>
        container.read(pendingChannelEditsProvider.notifier);
    Channel? find(List<Channel>? channels) =>
        channels?.where((channel) => channel.id == _edited).firstOrNull;
    // What screens show, and the list itself.
    Channel? shown() => find(container.read(listedChannelsProvider).value);
    Channel? listed() => find(container.read(channelsProvider).value);

    /// The open chat's header: its details read under the shared value.
    Channel header() {
      final details = container.read(channelDetailsProvider(_edited)).value!;
      final base = listed()!.mergeDetails(details);
      return container
              .read(channelMetadataValueProvider(_edited))
              ?.applyTo(base) ??
          base;
    }

    /// The kind:39000 reads sent, of member and details metadata and of the
    /// directory.
    int metadataReads() =>
        session.historyFilters.where((f) => f.kinds.contains(39000)).length +
        session.directoryQueryFilters.length;

    Future<void> load({bool member = true}) async {
      session = _FakeRelaySession(
        memberships: [if (member) _membership(_edited, 'me')],
        metadata: [_revision(1)],
      );
      container = _buildContainer(session: session);
      addTearDown(container.dispose);
      container.listen(listedChannelsProvider, (_, _) {});
      await container.read(channelsProvider.future);
      if (!member) await notifier().refresh(fetchDirectory: true);
      expect(shown()!.name, 'old');
    }

    /// Sends [edit] and lets the relay accept it once [accepted] completes,
    /// then lets the list read after it settle.
    Future<void> send(
      PendingChannelEdit edit, {
      Future<void>? accepted,
      FutureOr<void> Function()? onAccept,
    }) async {
      await edits().run(_edited, edit, () async {
        await accepted;
        await onAccept?.call();
      });
      await _settle();
    }

    test('a rename stays through lagging reads with only the read after it, '
        'and a newer revision from elsewhere replaces it', () async {
      await load();
      final reads = metadataReads();
      // Replicas still serve the revision before the rename.
      await send(PendingChannelEdit.details(name: 'new'));
      expect(shown()!.name, 'new');
      expect(listed()!.name, 'new');
      expect(metadataReads(), reads + 1);
      await notifier().refresh();
      expect(shown()!.name, 'new');
      session.metadata = [_revision(2, name: 'new')];
      await notifier().refresh();
      expect(shown()!.name, 'new');
      session.metadata = [_revision(3, name: 'theirs')];
      await notifier().refresh();
      expect(shown()!.name, 'theirs');
      expect(
        [
          ...session.historyFilters,
          ...session.directoryQueryFilters,
          ...session.queryBatches.expand((batch) => batch),
        ].where((f) => f.extensions.containsKey('consistency')),
        isEmpty,
      );
    });

    test('the header and the list show the newer of their reads, in both '
        'directions', () async {
      await load();
      container.listen(channelDetailsProvider(_edited), (_, _) {});
      container.listen(channelMetadataValueProvider(_edited), (_, _) {});
      await container.read(channelDetailsProvider(_edited).future);
      expect(header().name, 'old');

      // The list reads a newer revision than the header's details.
      session.metadata = [_revision(2, name: 'from list')];
      await notifier().refresh();
      expect(header().name, 'from list');
      // A lagging details read can't take it back.
      session.metadata = [_revision(1)];
      container.invalidate(channelDetailsProvider(_edited));
      await container.read(channelDetailsProvider(_edited).future);
      expect(header().name, 'from list');

      // The details read a newer revision than the list's.
      session.metadata = [_revision(3, name: 'from details')];
      container.invalidate(channelDetailsProvider(_edited));
      await container.read(channelDetailsProvider(_edited).future);
      expect(header().name, 'from details');
      expect(shown()!.name, 'from details');
      expect(listed()!.name, 'from details');
      // A lagging list read can't take it back.
      session.metadata = [_revision(2, name: 'from list')];
      await notifier().refresh();
      expect(shown()!.name, 'from details');
      expect(header().name, 'from details');
    });

    test("an unjoined chat's rename stays through the read after it and a "
        'lagging directory read', () async {
      await load(member: false);
      expect(shown()!.isMember, isFalse);
      await send(PendingChannelEdit.details(name: 'new'));
      expect(shown()!.name, 'new');
      await notifier().retryDirectory(directoryOnly: true);
      await _settle();
      expect(shown()!.name, 'new');
    });

    test('a directory read started before a rename and landing after a leave '
        'keeps the new name', () async {
      await load();
      await notifier().refresh(fetchDirectory: true);
      session.pauseNextDirectoryQuery();
      final directory = notifier().retryDirectory(directoryOnly: true);
      await session.nextDirectoryQueryStarted;
      await send(PendingChannelEdit.details(name: 'new'));
      session.memberships = const [];
      await notifier().refresh();
      session.resumePausedDirectoryQuery();
      await directory;
      await _settle();
      expect(shown()!.isMember, isFalse);
      expect(shown()!.name, 'new');
    });

    test('an OK that lands after a newer change from elsewhere leaves that '
        'change', () async {
      await load();
      final accepted = Completer<void>();
      final sent = send(
        PendingChannelEdit.details(name: 'mine'),
        accepted: accepted.future,
      );
      await _settle();
      expect(shown()!.name, 'mine');
      session.metadata = [_revision(3, name: 'theirs')];
      await notifier().refresh();
      accepted.complete();
      await sent;
      expect(shown()!.name, 'theirs');
      // A replica serving this client's own, older revision.
      session.metadata = [_revision(2, name: 'mine')];
      await notifier().refresh();
      expect(shown()!.name, 'theirs');
    });

    test('an Undo stays through lagging reads; the revision between them '
        'shows only until the next one is read', () async {
      await load();
      final batches = session.queryBatches.length;
      await send(PendingChannelEdit.archive(archived: true));
      expect(shown()!.isArchived, isTrue);
      // An archived chat's latest messages aren't read, though the replica
      // still serves it unarchived.
      expect(
        session.queryBatches
            .skip(batches)
            .expand((batch) => batch)
            .where(
              (f) =>
                  f.limit == 20 && (f.tags['#h']?.contains(_edited) ?? false),
            ),
        isEmpty,
      );
      await send(PendingChannelEdit.archive(archived: false));
      expect(shown()!.isArchived, isFalse);
      await notifier().refresh();
      expect(shown()!.isArchived, isFalse);
      session.metadata = [_revision(2, archived: true)];
      await notifier().refresh();
      expect(shown()!.isArchived, isTrue);
      session.metadata = [_revision(3)];
      await notifier().refresh();
      expect(shown()!.isArchived, isFalse);
    });

    test('a switch of identity drops the shared values and a details read '
        'from before it', () async {
      await load();
      container.listen(channelMetadataValueProvider(_edited), (_, _) {});
      expect(container.read(channelMetadataValuesProvider), isNotEmpty);
      final gate = Completer<void>();
      session.metadataGate = gate;
      container.listen(channelDetailsProvider(_edited), (_, _) {});
      container.invalidate(channelDetailsProvider(_edited));
      final details = container.read(channelDetailsProvider(_edited).future);
      await _settle();
      container.read(_testPubkeyProvider.notifier).set('other');
      await _settle();
      session.metadataGate = null;
      gate.complete();
      await details.then((_) {}, onError: (Object _) {});
      await _settle();
      expect(container.read(channelMetadataValuesProvider), isEmpty);
    });

    test(
      'a delete hides the chat through the read after it, reads no '
      'messages for it, and a later read can bring a live chat back',
      () async {
        await load();
        await notifier().refresh(fetchDirectory: true);
        await _settle();
        final refreshed = Completer<void>();
        session.metadataGate = refreshed;
        final sent = send(
          PendingChannelEdit.delete(),
          onAccept: () => notifier().noteConfirmedRemoval(_edited),
        );
        await _settle();
        // The list read after the OK is still in flight.
        expect(shown(), isNull);
        expect(listed(), isNotNull);
        session.metadataGate = null;
        refreshed.complete();
        await sent;
        // A background read doesn't read the chat's latest messages again.
        final batches = session.queryBatches.length;
        await notifier().fetchFresh(fetchLastMessage: false);
        expect(
          session.queryBatches
              .skip(batches)
              .expand((batch) => batch)
              .where(
                (f) =>
                    f.limit == 20 && (f.tags['#h']?.contains(_edited) ?? false),
              ),
          isEmpty,
        );
        // The relay accepted the delete but still serves the chat.
        expect(shown(), isNotNull);
        session
          ..memberships = const []
          ..metadata = const [];
        await notifier().refresh();
        expect(shown(), isNull);
      },
    );

    test('a directory read started before a delete does not bring the chat '
        'back, even as the first one', () async {
      await load();
      session.pauseNextDirectoryQuery();
      final directory = notifier().retryDirectory(directoryOnly: true);
      await session.nextDirectoryQueryStarted;
      await send(
        PendingChannelEdit.delete(),
        onAccept: () {
          notifier().noteConfirmedRemoval(_edited);
          session.memberships = const [];
        },
      );
      session.resumePausedDirectoryQuery();
      await directory;
      await _settle();
      expect(shown(), isNull);
      expect(listed(), isNull);
    });
  });
}
