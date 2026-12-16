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
  group('confirmed edits', () {
    late _ReplicaLagSession session;
    late ProviderContainer container;
    var skew = Duration.zero;

    ChannelsNotifier notifier() => container.read(channelsProvider.notifier);
    Channel? edited() => container
        .read(channelsProvider)
        .value
        ?.where((channel) => channel.id == _edited)
        .firstOrNull;

    Future<void> load({List<Override> overrides = const []}) async {
      skew = Duration.zero;
      session = _ReplicaLagSession(
        memberships: [_membership(_edited, 'me')],
        metadata: [_revision(1)],
      )..writerMetadata = [_revision(1)];
      container = _buildContainer(
        session: session,
        overrides: [
          ...overrides,
          channelDirectoryClockProvider.overrideWithValue(
            () => DateTime.now().add(skew),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(channelsProvider.future);
      expect(edited()!.name, 'old');
    }

    /// The relay accepts an edit the writer now serves as [writer], and the
    /// list reloads after it, as [PendingChannelEdits.run] does.
    Future<void> accept(
      List<NostrEvent> writer, {
      String? name,
      bool? archived,
      bool deleted = false,
    }) async {
      session.writerMetadata = writer;
      notifier().noteConfirmedEdit(
        _edited,
        name: name,
        archived: archived,
        deleted: deleted,
      );
      await notifier().refresh();
    }

    void endWindow() => skew += const Duration(seconds: 6);

    test(
      'a rename shows at once and through every read shortly after it, '
      'with no added read; later reads show changes from elsewhere',
      () async {
        await load();

        // A read whose replica answer lands after the OK.
        final gate = Completer<void>();
        session.metadataGate = gate;
        final inFlight = notifier().refresh();
        await _settle();
        session.writerMetadata = [_revision(2, name: 'new')];
        notifier().noteConfirmedEdit(_edited, name: 'new');
        expect(edited()!.name, 'new');
        final replicaReadsBefore = session.replicaMetadataReads;
        await notifier().refresh();
        session.metadataGate = null;
        gate.complete();
        await inFlight;
        await _settle();
        expect(edited()!.name, 'new');

        // Reads inside the window go to the writer instead of a replica.
        await notifier().refresh();
        expect(edited()!.name, 'new');
        expect(session.strongMetadataReads, 2);
        expect(session.replicaMetadataReads, replicaReadsBefore);

        // A failed writer read falls back to the replica read.
        session.strongMetadataFailures = 1;
        await notifier().refresh();
        expect(container.read(channelsProvider).hasError, isFalse);
        expect(session.replicaMetadataReads, replicaReadsBefore + 1);

        // After the window, reads leave the writer alone, and a later rename
        // from elsewhere shows.
        endWindow();
        session.metadata = [_revision(3, name: 'theirs')];
        await notifier().refresh();
        expect(edited()!.name, 'theirs');
        expect(session.strongMetadataReads, 3);
      },
    );

    test('an Undo stays shown while replicas still serve the revisions '
        'before it', () async {
      await load();
      await accept([_revision(2, archived: true)], archived: true);
      expect(edited()!.isArchived, isTrue);
      await accept([_revision(3)], archived: false);
      for (final replica in [_revision(1), _revision(2, archived: true)]) {
        session.metadata = [replica];
        await notifier().refresh();
        expect(edited()!.isArchived, isFalse, reason: replica.id);
      }
    });

    test("reads after an edit leave the open chat's details alone", () async {
      var detailsBuilds = 0;
      await load(
        overrides: [
          channelDetailsProvider.overrideWith((ref, id) async {
            detailsBuilds++;
            return ChannelDetails.fromChannel(edited()!);
          }),
        ],
      );
      container.listen(channelDetailsProvider(_edited), (_, _) {});
      await container.read(channelDetailsProvider(_edited).future);
      final before = detailsBuilds;
      await accept([_revision(2, name: 'new')], name: 'new');
      await notifier().refresh();
      await _settle();
      expect(edited()!.name, 'new');
      expect(detailsBuilds, before);
    });

    test('a delete stays gone through a lagging replica and its directory '
        "entry, with no read for the deleted chat's messages", () async {
      await load();
      await notifier().refresh(fetchDirectory: true);
      await _settle();
      final batchesBefore = session.queryBatches.length;
      await accept(const [], deleted: true);
      expect(edited(), isNull);
      // The replica still lists it, as a member channel and in the directory.
      await notifier().fetchFresh(fetchLastMessage: false);
      await notifier().retryDirectory(directoryOnly: true);
      await _settle();
      expect(edited(), isNull);
      expect(
        session.queryBatches
            .skip(batchesBefore)
            .expand((batch) => batch)
            .where((filter) => filter.tags['#h']?.contains(_edited) ?? false),
        isEmpty,
      );
    });

    test('a directory read started before a delete does not bring the chat '
        'back, even as the first one', () async {
      await load();
      session.pauseNextDirectoryQuery();
      final directory = notifier().retryDirectory(directoryOnly: true);
      await session.nextDirectoryQueryStarted;
      await accept(const [], deleted: true);
      session.resumePausedDirectoryQuery();
      await directory;
      await _settle();
      expect(edited(), isNull);
    });

    test("a renamed open chat's directory row keeps the new name after "
        'leaving', () async {
      await load();
      await notifier().refresh(fetchDirectory: true);
      await accept([_revision(2, name: 'new')], name: 'new');
      // Left: the directory read before the rename still holds 'old'.
      endWindow();
      session.memberships = const [];
      await notifier().refresh();
      expect(edited()!.isMember, isFalse);
      expect(edited()!.name, 'new');
    });
  });
}

/// A relay whose replicas serve [metadata] while only `consistency: strong`
/// reads see the writer's [writerMetadata].
class _ReplicaLagSession extends _FakeRelaySession {
  _ReplicaLagSession({required super.memberships, super.metadata});

  List<NostrEvent> writerMetadata = const [];
  int strongMetadataReads = 0;
  int strongMetadataFailures = 0;
  int replicaMetadataReads = 0;

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) {
    if (filter.kinds.contains(39000)) replicaMetadataReads++;
    return super.fetchHistory(filter, timeout: timeout);
  }

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (filters case [final filter]
        when filter.kinds.length == 1 &&
            filter.kinds.single == 39000 &&
            filter.extensions['consistency'] == 'strong') {
      final ids = filter.tags['#d']?.toSet();
      // A directory page past the first.
      if (ids == null && filter.until != null) return const [];
      if (ids != null) strongMetadataReads++;
      if (strongMetadataFailures > 0) {
        strongMetadataFailures--;
        throw Exception('writer read failed');
      }
      return [
        for (final event in writerMetadata)
          if (ids == null || ids.contains(event.getTagValue('d'))) event,
      ];
    }
    return super.queryRelay(filters, timeout: timeout);
  }
}
