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

    ChannelsNotifier notifier() => container.read(channelsProvider.notifier);
    Channel? edited() => container
        .read(channelsProvider)
        .value
        ?.where((channel) => channel.id == _edited)
        .firstOrNull;

    Future<void> load() async {
      session = _ReplicaLagSession(
        memberships: [_membership(_edited, 'me')],
        metadata: [_revision(1)],
      )..writerMetadata = [_revision(1)];
      container = _buildContainer(session: session);
      addTearDown(container.dispose);
      await container.read(channelsProvider.future);
      expect(edited()!.name, 'old');
    }

    test('a rename shows through reads that start before and after the OK, '
        'until a replica catches up with the writer', () async {
      await load();

      // A read whose replica answer lands after the OK.
      final gate = Completer<void>();
      session.metadataGate = gate;
      final inFlight = notifier().refresh();
      await _settle();
      session.writerMetadata = [_revision(2, name: 'new')];
      notifier().noteConfirmedEdit(_edited, name: 'new');
      expect(edited()!.name, 'new');
      session.metadataGate = null;
      gate.complete();
      await inFlight;
      expect(edited()!.name, 'new');
      expect(session.strongMetadataReads, 1);

      // A refresh just after the OK, with the replica still behind, and one
      // whose writer read fails: both keep the rename and finish loading.
      await notifier().refresh();
      expect(edited()!.name, 'new');
      session.strongMetadataFailures = 1;
      await notifier().refresh();
      expect(edited()!.name, 'new');
      expect(container.read(channelsProvider).hasError, isFalse);
      expect(session.strongMetadataReads, 3);

      // Once a replica shows the writer's revision, reads leave the writer
      // alone, and a later rename from elsewhere shows.
      session.metadata = [_revision(2, name: 'new')];
      await notifier().refresh();
      expect(edited()!.name, 'new');
      session.metadata = [_revision(3, name: 'theirs')];
      await notifier().refresh();
      expect(edited()!.name, 'theirs');
      expect(session.strongMetadataReads, 3);
    });

    test("another device's edit in the same second replaces ours once the "
        'writer has it, at one writer read per list read', () async {
      await load();
      session.writerMetadata = [_revision(2, name: 'new')];
      notifier().noteConfirmedEdit(_edited, name: 'new');
      await notifier().refresh();
      expect(session.strongMetadataReads, 1);

      final theirs = _revision(2, name: 'theirs', id: 'theirs');
      session
        ..writerMetadata = [theirs]
        ..metadata = [theirs];
      await notifier().refresh();
      expect(edited()!.name, 'theirs');
      expect(session.strongMetadataReads, 2);
      await notifier().refresh();
      expect(edited()!.name, 'theirs');
      expect(session.strongMetadataReads, 2);
    });

    test('a read whose replica answer came before the OK still installs the '
        'edit', () async {
      await load();
      final gate = Completer<void>();
      session.latestBatchGate = gate;
      final inFlight = notifier().refresh();
      await _waitUntil(() => session.latestBatchGate == null);
      session.writerMetadata = [_revision(2, archived: true)];
      notifier().noteConfirmedEdit(_edited, archived: true);
      gate.complete();
      await inFlight;
      expect(edited()!.isArchived, isTrue);
      expect(session.strongMetadataReads, 0);

      await notifier().refresh();
      expect(edited()!.isArchived, isTrue);
      expect(session.strongMetadataReads, 1);
    });

    test('an Undo stays shown while replicas pass through the revisions '
        'before it', () async {
      await load();
      session.writerMetadata = [_revision(2, archived: true)];
      notifier().noteConfirmedEdit(_edited, archived: true);
      await notifier().refresh();
      expect(edited()!.isArchived, isTrue);

      session.writerMetadata = [_revision(3)];
      notifier().noteConfirmedEdit(_edited, archived: false);
      expect(edited()!.isArchived, isFalse);
      // The pre-archive revision matches the Undo's value, then the
      // archive's own revision arrives.
      for (final replica in [_revision(1), _revision(2, archived: true)]) {
        session.metadata = [replica];
        await notifier().refresh();
        expect(edited()!.isArchived, isFalse, reason: replica.id);
      }
      expect(session.strongMetadataReads, 3);
      session.metadata = [_revision(3)];
      await notifier().refresh();
      expect(edited()!.isArchived, isFalse);
      expect(session.strongMetadataReads, 3);
    });

    test('an edit accepted while a writer read is out stays shown', () async {
      await load();
      session.writerMetadata = [_revision(2, name: 'new')];
      notifier().noteConfirmedEdit(_edited, name: 'new');
      final gate = Completer<void>();
      session.writerGate = gate;
      final inFlight = notifier().refresh();
      await _waitUntil(() => session.strongMetadataReads == 1);
      session.writerMetadata = [_revision(3, name: 'new', archived: true)];
      notifier().noteConfirmedEdit(_edited, archived: true);
      session.writerGate = null;
      gate.complete();
      await inFlight;
      // The writer's answer predates the archive, which stays shown.
      expect(edited()!.name, 'new');
      expect(edited()!.isArchived, isTrue);

      session.metadata = [_revision(2, name: 'new')];
      await notifier().refresh();
      expect(edited()!.isArchived, isTrue);
      expect(session.strongMetadataReads, 2);
    });

    test('a delete stays gone until a replica no longer lists the '
        'channel', () async {
      await load();
      session.writerMetadata = const [];
      notifier().noteConfirmedEdit(_edited, deleted: true);
      expect(edited(), isNull);
      await notifier().refresh();
      expect(edited(), isNull);
      expect(session.strongMetadataReads, 1);

      session
        ..memberships = const []
        ..metadata = const [];
      await notifier().refresh();
      expect(edited(), isNull);
      expect(session.strongMetadataReads, 1);
    });
  });
}

/// A relay whose replicas serve member metadata ([metadata]) while only
/// `consistency: strong` reads see the writer's [writerMetadata].
class _ReplicaLagSession extends _FakeRelaySession {
  _ReplicaLagSession({required super.memberships, super.metadata});

  List<NostrEvent> writerMetadata = const [];
  int strongMetadataReads = 0;
  int strongMetadataFailures = 0;

  /// While set, writer metadata reads wait for it to complete.
  Completer<void>? writerGate;

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    if (filters case [final filter]
        when filter.kinds.length == 1 &&
            filter.kinds.single == 39000 &&
            filter.extensions['consistency'] == 'strong') {
      strongMetadataReads++;
      final ids = filter.tags['#d']!.toSet();
      final snapshot = writerMetadata
          .where((event) => ids.contains(event.getTagValue('d')))
          .toList();
      await writerGate?.future;
      if (strongMetadataFailures > 0) {
        strongMetadataFailures--;
        throw Exception('writer read failed');
      }
      return snapshot;
    }
    return super.queryRelay(filters, timeout: timeout);
  }
}
