part of '../compose_bar_test.dart';

class _ControlledDraftFiles extends DraftFiles {
  _ControlledDraftFiles(super.root);
  Completer<void>? copying;
  Completer<void>? opening;
  bool fail = false;
  int copies = 0;

  @override
  Future<XFile?> copy(
    String scope,
    XFile source, {
    String? reservedLeaf,
  }) async {
    copies++;
    if (copying case final hold?) await hold.future;
    if (fail) throw const FileSystemException('copy refused');
    return super.copy(scope, source, reservedLeaf: reservedLeaf);
  }

  @override
  Future<XFile> open(String scope, DraftAttachment item) async {
    if (opening case final hold?) await hold.future;
    return super.open(scope, item);
  }
}

// The first publish reaches the relay, but its OK never reaches the client.
class _LosePhotoAck extends _ConnectedRelay {
  final events = <NostrEvent>[];

  @override
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async {
    events.add(event);
    if (events.length == 1) throw RelayAckLostError();
    return event;
  }
}

void draftAttachmentTests() {
  testWidgets(
    'an accepted thread photo whose OK is lost keeps one signed event',
    (tester) async {
      final root = Directory.systemTemp.createTempSync('lost-photo-ack-');
      addTearDown(() => root.deleteSync(recursive: true));
      final account = nostr.Keys.generate();
      final scope = (communityId: 'one', pubkey: account.public);
      final store = TextOutboxStore(directory: () async => root);
      addTearDown(store.close);
      final relay = _LosePhotoAck();
      final sender = SendMessage(
        signedEventRelay: SignedEventRelay(session: relay, nsec: account.nsec),
        fetchMembers: (_) async => const [],
        readUserCache: () => const {},
        addLocalMessage: (_, _) {},
        completeLocalMessage: (_, _) {},
        removeLocalMessage: (_, _) {},
      );
      var queued = false;
      await tester.pumpWidget(
        _buildComposeBar(
          threadHeadId: 'parent',
          uploadService: _MixedGalleryService(XFile('unused.mp4')),
          onSend: (content, recipients, {mediaTags = const []}) => sender(
            channelId: 'channel-1',
            parentEventId: 'parent',
            rootEventId: 'root',
            content: content,
            mentionPubkeys: recipients,
            mediaTags: mediaTags,
          ),
          onQueueText:
              (
                id,
                text,
                content,
                recipients,
                tags, {
                possiblySent,
                bool failed = false,
                List<String>? dmPartners,
                TextOutboxScope? sentScope,
              }) async {
                await store.enqueue(scope, id, (
                  channelId: 'channel-1',
                  parentId: 'parent',
                  rootId: 'root',
                  text: text,
                  content: content,
                  recipients: recipients,
                  tags: tags,
                  implicitSoloAgent: null,
                  personal: false,
                  dmPartners: null,
                  mentions: null,
                ), possiblySent: possiblySent);
                queued = true;
              },
        ),
      );
      await _expandComposer(tester);
      final field = tester.widget<TextField>(find.byType(TextField));
      field.contentInsertionConfiguration!.onContentInserted(
        KeyboardInsertedContent(
          mimeType: 'image/png',
          uri: 'content://clipboard/photo.png',
          data: _pngBytes,
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(BuzzIcons.arrowUp));
      await _pumpUntilUpload(tester, () => queued);
      await tester.pumpAndSettle();
      expect(find.text('Not sent'), findsNothing);
      expect(find.text('Retry'), findsNothing);
      await tester.runAsync(() async {
        final reopened = TextOutboxStore(directory: () async => root);
        addTearDown(reopened.close);
        final pending = (await reopened.list(scope)).single;
        expect(pending.signedEvent!.toJson(), relay.events.single.toJson());
        expect(pending.draft.tags.any((t) => t.first == 'imeta'), isTrue);
        await TextOutboxDelivery(
          store: reopened,
          releaseDraft: (_) async => true,
          sender: sender,
          showAccepted: (_, _) {},
        ).drain(scope, () => true);
        expect(await reopened.list(scope), isEmpty);
      });
      expect(relay.events, hasLength(2));
      expect(relay.events.last.toJson(), relay.events.first.toJson());
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('late upload cleanup retries in its original community only', () async {
    final prefs = _ComposerSpeechPrefs(_testPrefs);
    final config = RelayConfig(
      baseUrl: 'https://a.example',
      nsec: nostr.Keys.generate().nsec,
    );
    final container = ProviderContainer(
      overrides: [
        savedPrefsProvider.overrideWithValue(prefs),
        relayConfigProvider.overrideWith(
          () => _SwitchableRelayConfigNotifier(config),
        ),
      ],
    );
    addTearDown(container.dispose);
    final drafts = container.read(composeDraftsProvider.notifier);
    drafts.save(
      key: 'c',
      channelId: 'c',
      text: 'sent',
      attachments: [
        DraftAttachment(
          kind: DraftAttachmentKind.image,
          name: 'a.png',
          leaf: 'a' * 32,
        ),
      ],
    );
    final finish = drafts.beginUpload('c')!;
    expect(await drafts.pendingWrite, isTrue);
    final original = drafts.scope;
    container
        .read(relayConfigProvider.notifier)
        .update(baseUrl: 'https://b.example');
    expect(container.read(composeDraftsProvider), isEmpty);
    drafts.save(key: 'c', channelId: 'c', text: 'leave me');
    await drafts.pendingWrite;
    prefs.rejectNextDraftWrite = true;
    expect(await finish(true), isTrue);
    expect(prefs.rejectNextDraftWrite, isFalse);
    await prefs.reload();
    expect(jsonDecode(prefs.getString(original)!), isEmpty);
    expect(drafts.textFor('c'), 'leave me');
  });

  testWidgets(
    'starting a voice note prevents a failed upload from restoring its draft',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('voice-draft-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final files = _ControlledDraftFiles(() async => temp);
      final prefs = _ComposerSpeechPrefs(_testPrefs);
      _testPrefs = prefs;
      final config = RelayConfig(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
      );
      final uploadService = _FakeVoiceNoteUploadService()
        ..pendingVoiceNoteUpload = Completer<BlobDescriptor>()
        ..file = XFile('${temp.path}/extra.txt');
      final sources = [
        for (final n in [1, 2])
          File('${temp.path}/voice-$n.m4a')..writeAsBytesSync([n]),
      ];
      var index = 0;
      Future<void> open([String? thread]) async {
        await tester.pumpWidget(
          _buildComposeBar(
            composeBarKey: thread ?? 'channel',
            threadHeadId: thread,
            appLifecycle: _FakeAppLifecycleNotifier.new,
            overrides: [draftFilesProvider.overrideWithValue(files)],
            relayConfig: () => _SwitchableRelayConfigNotifier(config),
            uploadService: uploadService,
            voiceNoteRecorderFactory: () =>
                _FakeVoiceNoteRecorder(path: sources[index++].path),
            voiceNotePlayerFactory: _FakeVoiceNotePlayer.new,
            onSend: (_, _, {mediaTags = const <List<String>>[]}) async {},
          ),
        );
        await tester.pumpAndSettle();
      }

      ProviderContainer container() =>
          ProviderScope.containerOf(tester.element(find.byType(ComposeBar)));
      ComposeDraft? draft() => container()
          .read(composeDraftsProvider.notifier)
          .draftFor('channel-1');
      final stop = find.byKey(const ValueKey('voice-note-recorder-stop'));
      Future<void> record() async {
        await _openAttachmentMenu(tester);
        await tester.tap(find.text('Voice note'));
        await tester.pumpAndSettle();
      }

      await open();
      await record();
      await tester.tap(stop);
      await _pumpUntilUpload(tester, () => !sources.first.existsSync());
      await tester.pumpAndSettle();
      final first = draft()!.attachments.single;
      expect(first.waveform, hasLength(36));
      final sendButton = find
          .widgetWithIcon(IconButton, BuzzIcons.arrowUp)
          .hitTestable();
      await _pumpUntilUpload(
        tester,
        () => tester.widget<IconButton>(sendButton).onPressed != null,
      );
      await tester.tap(sendButton);
      await tester.pump();
      expect(uploadService.uploadedRecording!.file.path, endsWith(first.leaf!));
      await record();
      uploadService.pendingVoiceNoteUpload!.completeError(
        Exception('upload failed'),
      );
      await tester.pumpAndSettle();
      expect(stop, findsOneWidget);
      expect(draft(), isNull);
      expect(container().read(composeDraftsProvider).single.recovered, isTrue);

      files.copying = Completer<void>();
      await tester.tap(stop);
      await _pumpUntilUpload(tester, () => files.copies == 2);
      // Leave before the copy finishes, then refuse its first write.
      await open('different');
      prefs.rejectNextDraftWrite = true;
      files.copying!.complete();
      await _pumpUntilUpload(tester, () => !sources.last.existsSync());
      expect(prefs.rejectNextDraftWrite, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
      await prefs.reload();
      files.opening = Completer<void>();
      await open();
      final second = draft()!.attachments.single;
      expect(second.name, 'voice-2.m4a');
      expect(
        container()
            .read(composeDraftsProvider)
            .singleWhere((d) => d.recovered)
            .attachments
            .single
            .leaf,
        first.leaf,
      );
      await _openAttachmentMenu(tester);
      await tester.tap(find.text('Files'));
      await tester.pumpAndSettle();
      expect(
        find.text('A voice note must be the only attachment.'),
        findsOneWidget,
      );
      await _openAttachmentMenu(tester);
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('camera-preview')), findsNothing);
      expect(
        container()
            .read(composeDraftsProvider.notifier)
            .cameraOpen('channel-1'),
        isFalse,
      );
      expect(
        find.text('A voice note must be the only attachment.'),
        findsOneWidget,
      );
      files.opening!.complete();
      final preview = find.byWidgetPredicate(
        (widget) => widget.key.toString().contains(second.leaf!),
      );
      await _pumpUntilUpload(tester, () => preview.evaluate().isNotEmpty);
      expect(draft()!.attachments.single.leaf, second.leaf);
      final store = container().read(composeDraftsProvider.notifier);
      store.remove('channel-1');
      await tester.pumpAndSettle();
      final transient = File('${temp.path}/transient.m4a')
        ..writeAsBytesSync([3]);
      final note = DraftAttachment(
        id: 'note',
        kind: DraftAttachmentKind.voiceNote,
        name: 'transient.m4a',
        temporary: XFile(transient.path),
        ownsTemporary: true,
        duration: const Duration(seconds: 3),
        waveform: const [0.25, 0.5],
        mime: 'audio/mp4',
      );
      store.save(
        key: 'channel-1',
        channelId: 'channel-1',
        text: '',
        attachments: [note],
      );
      files.copying = Completer<void>();
      files.fail = true;
      final result = store.retain(note);
      await open('away');
      final relay = container().read(relayConfigProvider.notifier);
      relay.update(baseUrl: 'https://other.example');
      expect(container().read(composeDraftsProvider), isEmpty);
      files.copying!.complete();
      expect(await result, isFalse);
      relay.update(baseUrl: config.baseUrl, nsec: config.nsec);
      await tester.pumpAndSettle();
      await open();
      final restored = draft()!.attachments.single;
      expect((await files.open(store.scope, restored)).path, transient.path);
      expect(transient.readAsBytesSync(), [3]);
      // A successful private copy followed by two failed writes keeps
      // ownership of the original until a later discard succeeds.
      files.fail = false;
      prefs.rejectDraftWrites = true;
      final retry = store.retain(restored);
      await _pumpUntilUpload(
        tester,
        () => draft()?.attachments.single.leaf != null,
      );
      expect(await retry, isFalse);
      expect(transient.existsSync(), isTrue);
      prefs.rejectDraftWrites = false;
      final copied = draft()!.attachments.single.leaf!;
      store.remove('channel-1');
      await _pumpUntilUpload(
        tester,
        () =>
            !transient.existsSync() &&
            !temp.listSync(recursive: true).any((e) => e.path.endsWith(copied)),
      );
      expect(
        container().read(composeDraftsProvider).single.attachments.single.leaf,
        first.leaf,
      );
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'pending picks survive Back and a failed send stays separate from newer work',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('overlap-');
      addTearDown(() => temp.deleteSync(recursive: true));
      final files = _ControlledDraftFiles(() async => temp);
      final source = File('${temp.path}/source.png')
        ..writeAsBytesSync(_pngBytes);
      var response = Completer<http.Response>();
      var requests = 0;
      final config = RelayConfig(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
      );
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        pickGalleryImage: () async => XFile(source.path),
        pickGalleryVideo: () async => null,
        httpClient: http_testing.MockClient((request) async {
          requests++;
          return response.future;
        }),
      );
      final textSend = Completer<void>();
      var textStarted = false;
      Future<void> open([String key = 'editor']) => tester.pumpWidget(
        _buildComposeBar(
          composeBarKey: key,
          relayConfig: () => _SwitchableRelayConfigNotifier(config),
          overrides: [draftFilesProvider.overrideWithValue(files)],
          uploadService: service,
          onSend: (_, _, {mediaTags = const []}) async {
            textStarted = true;
            ComposerSendOrigin.didInsertLocalMessage();
            await textSend.future;
          },
        ),
      );
      await open();
      await _expandComposer(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ComposeBar)),
      );
      final drafts = container.read(composeDraftsProvider.notifier);
      ComposeDraft? current() => drafts.draftFor('channel-1');
      ComposeDraft other() =>
          container.read(composeDraftsProvider).singleWhere((d) => d.recovered);
      final remove = find.byTooltip('Remove attachment');
      Future<void> photos(int n) async {
        await _pumpUntilUpload(tester, () => remove.evaluate().length == n);
        await tester.pumpAndSettle();
      }

      Future<void> send() async {
        response = Completer<http.Response>();
        final previous = requests;
        await tester.tap(find.byIcon(BuzzIcons.arrowUp).hitTestable());
        await _pumpUntilUpload(tester, () => requests > previous);
      }

      Future<void> reject() async {
        response.complete(http.Response('rejected', 400));
        await tester.pumpAndSettle();
      }

      await _openSystemPhotoPicker(tester);
      await photos(1);
      await _pumpUntilUpload(
        tester,
        () => current()?.attachments.single.leaf != null,
      );
      final a = current()!.attachments.single.leaf!;
      await send();
      files.copying = Completer<void>();
      await _openSystemPhotoPicker(tester);
      await photos(1);
      expect(current()!.attachments.single.temporary, isNotNull);
      await reject();
      expect(other().attachments.single.leaf, a);
      expect(find.text('Retry'), findsOneWidget);
      await _expandComposer(tester);
      await tester.enterText(find.byType(TextField), 'new caption');
      await open('reopened');
      await photos(1);
      await _expandComposer(tester);
      expect(current()!.text, 'new caption');
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, BuzzIcons.arrowUp),
            )
            .onPressed,
        isNotNull,
      );
      files.copying!.complete();
      await _pumpUntilUpload(
        tester,
        () => current()?.attachments.single.leaf != null,
      );
      final b = current()!.attachments.single.leaf!;
      expect(b, isNot(a));
      expect(current()!.text, 'new caption');
      expect(other().attachments.single.leaf, a);
      // A retry cannot replace a second captionless photo.
      await tester.enterText(find.byType(TextField), '');
      response = Completer<http.Response>();
      await tester.tap(find.text('Retry'));
      await _pumpUntilUpload(tester, () => requests == 2);
      await reject();
      expect(current()!.attachments.single.leaf, b);
      expect(other().attachments.single.leaf, a);
      await tester.tap(remove);
      await tester.pumpAndSettle();
      await _pumpUntilUpload(
        tester,
        () => !temp.listSync(recursive: true).any((f) => f.path.endsWith(b)),
      );
      expect(
        temp.listSync(recursive: true).any((f) => f.path.endsWith(a)),
        isTrue,
      );

      // Retry while an unrelated text send clears and later restores its field.
      response = Completer<http.Response>();
      await tester.tap(find.text('Retry'));
      await _pumpUntilUpload(tester, () => requests == 3);
      await open('another');
      await tester.pumpAndSettle();
      await _expandComposer(tester);
      await tester.enterText(find.byType(TextField), 'text in flight');
      await tester.pumpAndSettle();
      await tester.tap(find.byIcon(BuzzIcons.arrowUp).hitTestable());
      await _pumpUntilUpload(tester, () => textStarted);
      response.complete(http.Response('rejected', 400));
      await _pumpUntilUpload(
        tester,
        () => find.text('Retry').evaluate().isNotEmpty,
      );
      expect(current(), isNull);
      textSend.completeError(Exception('text rejected'));
      await tester.pumpAndSettle();
      expect(current()!.text, 'text in flight');
      expect(other().attachments.single.leaf, a);

      // A new batch can be sent before its private copies are ready.
      await tester.pump(const Duration(seconds: 8));
      await tester.pumpAndSettle();
      await _openSystemPhotoPicker(tester);
      await photos(1);
      await _pumpUntilUpload(
        tester,
        () => current()?.attachments.single.leaf != null,
      );
      files.copying = Completer<void>();
      files.fail = true;
      await _openSystemPhotoPicker(tester);
      await photos(2);
      await send();
      files.copying!.complete();
      await _expandComposer(tester);
      await tester.enterText(find.byType(TextField), 'next');
      await reject();
      expect(current()!.text, 'next');
      final failed = container
          .read(composeDraftsProvider)
          .singleWhere((d) => d.attachments.length == 2);
      expect(failed.attachments.last.temporary, isNotNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await _testPrefs.reload();
      await open();
      await tester.pumpAndSettle();
      final before = requests;
      await tester.tap(
        find.descendant(
          of: find.byKey(ValueKey(failed.key)),
          matching: find.text('Retry'),
        ),
      );
      await _pumpUntilUpload(
        tester,
        () =>
            find.textContaining('Attachment unavailable').evaluate().isNotEmpty,
      );
      expect(find.textContaining('Attachment unavailable'), findsOneWidget);
      expect(requests, before);
      final reloaded = ProviderScope.containerOf(
        tester.element(find.byType(ComposeBar)),
      );
      final store = reloaded.read(composeDraftsProvider.notifier);
      const gif = DraftAttachment(
        kind: DraftAttachmentKind.gif,
        name: 'GIF',
        url: 'https://example.org/g.gif',
        preview: 'https://example.org/p.gif',
      );
      for (var i = 0; i < 48; i++) {
        store.save(
          key: 'other-$i',
          channelId: 'other-$i',
          text: '',
          attachments: [gif],
        );
      }
      expect(store.hasAttachmentSlot, isFalse);
      await _openAttachmentMenu(tester);
      await tester.tap(find.text('Camera'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('camera-preview')), findsNothing);
      expect(find.textContaining('Attachment limit'), findsOneWidget);
      await _openSystemPhotoPicker(tester);
      await tester.pumpAndSettle();
      expect(find.textContaining('Attachment limit'), findsOneWidget);
      expect(store.draftFor('channel-1')!.attachments, isEmpty);
      expect(
        reloaded
            .read(composeDraftsProvider)
            .where((d) => d.attachments.isNotEmpty),
        hasLength(50),
      );
      store.remove('other-0');
      store.save(
        key: 'channel-1',
        channelId: 'channel-1',
        text: 'next',
        attachments: List.filled(
          32,
          DraftAttachment(
            kind: DraftAttachmentKind.image,
            name: 'source.png',
            temporary: XFile(source.path),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await _openSystemPhotoPicker(tester);
      await tester.pumpAndSettle();
      expect(store.draftFor('channel-1')!.attachments, hasLength(32));
      final edit = find.descendant(
        of: find.byKey(ValueKey(failed.key)),
        matching: find.text('Edit'),
      );
      await tester.ensureVisible(edit);
      await tester.tap(edit);
      await tester.pumpAndSettle();
      expect(store.draftFor('channel-1')!.attachments, hasLength(32));
      expect(store.draftFor(failed.key), isNotNull);
      store.remove('channel-1');
      await tester.pumpAndSettle();
      await tester.ensureVisible(edit);
      await tester.tap(edit);
      await photos(2);
      expect(store.draftFor(failed.key), isNull);
      expect(store.draftFor('channel-1')!.text, 'text in flight');
      await tester.tap(remove.last);
      await tester.pumpAndSettle();
      expect(
        store.draftFor('channel-1')!.attachments.single.leaf,
        failed.attachments.first.leaf,
      );
      expect(store.draftFor('channel-1')!.text, 'text in flight');
      expect(source.existsSync(), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'picked photos survive Back, restart and an app directory move, then discard and send release only their own copies',
    (tester) async {
      final temp = Directory.systemTemp.createTempSync('draft-photos-');
      addTearDown(() => temp.deleteSync(recursive: true));
      var root = Directory('${temp.path}/support');
      final source = File('${temp.path}/pick.png')..writeAsBytesSync(_pngBytes);
      final config = RelayConfig(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
      );
      final prefs = _ComposerSpeechPrefs(_testPrefs);
      _testPrefs = prefs;
      final sent = <String>[];
      final cleanup = Completer<void>();
      final interrupted = Completer<http.Response>();
      final failed = Completer<http.Response>();
      var attempts = 0;
      final remove = find.byTooltip('Remove attachment');
      final service = MediaUploadService(
        baseUrl: 'https://relay.example',
        nsec: nostr.Keys.generate().nsec,
        pickGalleryImage: () async => XFile(source.path),
        pickGalleryVideo: () async => null,
        httpClient: http_testing.MockClient((request) async {
          expect(request.bodyBytes, _pngBytes);
          if (++attempts == 1) return interrupted.future;
          if (attempts == 2) return failed.future;
          return http.Response(
            jsonEncode({
              'url': 'https://relay.example/media/pick.png',
              'sha256': 'a' * 64,
              'size': _pngBytes.length,
              'type': 'image/png',
              'uploaded': 1,
            }),
            200,
          );
        }),
      );
      List<File> copies() => root.existsSync()
          ? root.listSync(recursive: true).whereType<File>().toList()
          : [];
      Future<void> open({
        String? thread,
        String text = '',
        bool photo = false,
      }) async {
        await tester.pumpWidget(
          _buildComposeBar(
            composeBarKey: thread ?? 'channel',
            threadHeadId: thread,
            overrides: [
              textOutboxDirectoryProvider.overrideWith((_) async => root),
            ],
            relayConfig: () => _SwitchableRelayConfigNotifier(config),
            uploadService: service,
            onSend: (content, recipients, {mediaTags = const []}) async {
              sent.add(content);
              prefs.holdNextDraftWrite = cleanup;
              prefs.rejectNextDraftWrite = true;
            },
          ),
        );
        await tester.pumpAndSettle();
        await _expandComposer(tester);
        if (photo) {
          await _pumpUntilUpload(tester, () => remove.evaluate().isNotEmpty);
          await tester.pumpAndSettle();
        }
        expect(remove, photo ? findsOneWidget : findsNothing);
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          text,
        );
      }

      Future<void> pick() async {
        await _openSystemPhotoPicker(tester);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(ComposeBar)),
        );
        await _pumpUntilUpload(
          tester,
          () => container
              .read(composeDraftsProvider)
              .every(
                (d) =>
                    d.attachments.isNotEmpty &&
                    d.attachments.single.leaf != null,
              ),
        );
        await tester.pumpAndSettle();
        await _pumpUntilUpload(tester, () => remove.evaluate().isNotEmpty);
        await tester.pumpAndSettle();
      }

      Future<void> close() async {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpAndSettle();
      }

      await open();
      await tester.enterText(find.byType(TextField), 'Apple');
      await pick();
      expect(copies().single.readAsBytesSync(), _pngBytes);
      expect(source.existsSync(), isTrue);
      await open(thread: 'reply');
      await pick();
      expect(copies(), hasLength(2));
      await open(text: 'Apple', photo: true);
      await close();
      source.deleteSync();
      await _testPrefs.reload();
      await open(thread: 'reply', photo: true);
      await close();
      root = root.renameSync('${temp.path}/updated-support');
      await open(thread: 'reply', photo: true);
      await tester.tap(remove);
      await _pumpUntilUpload(tester, () => copies().length == 1);
      await close();
      await open(thread: 'reply');
      await open(text: 'Apple', photo: true);
      // Leaving during upload must not surrender the only copy.
      await tester.tap(find.byIcon(BuzzIcons.arrowUp).hitTestable());
      await _pumpUntilUpload(tester, () => attempts == 1);
      // Same live process. The upload is already running and must not
      // reappear as an invitation to send the same photo again.
      await open(thread: 'reply');
      await open();
      await close();
      interrupted.complete(http.Response('rejected', 400));
      await tester.pump();
      await _testPrefs.reload();
      await open();
      expect(find.text('Retry'), findsOneWidget);
      expect(sent, isEmpty);
      expect(copies().single.readAsBytesSync(), _pngBytes);
      await close();
      // An unavailable file never turns this into a text-only send.
      final saved = copies().single;
      saved.deleteSync();
      await open();
      await tester.tap(find.text('Retry'));
      await _pumpUntilUpload(
        tester,
        () =>
            find.textContaining('Attachment unavailable').evaluate().isNotEmpty,
      );
      expect(attempts, 1);
      await close();
      saved.writeAsBytesSync(_pngBytes);
      await open();
      await tester.tap(find.text('Retry'));
      await _pumpUntilUpload(tester, () => attempts == 2);
      await tester.enterText(find.byType(TextField), 'Next message');
      failed.complete(http.Response('rejected', 400));
      await tester.pumpAndSettle();
      await close();
      await open(text: 'Next message');
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ComposeBar)),
      );
      expect(
        container
            .read(composeDraftsProvider)
            .singleWhere((d) => d.recovered)
            .text,
        'Apple',
      );
      await tester.tap(find.text('Retry'));
      await _pumpUntilUpload(tester, () => sent.isNotEmpty);
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('compose-upload-progress')),
        findsNothing,
      );
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(IconButton, BuzzIcons.arrowUp),
            )
            .onPressed,
        isNotNull,
      );
      expect(copies(), hasLength(1));
      cleanup.complete();
      await _pumpUntilUpload(tester, () => copies().isEmpty);
      expect(
        sent.single,
        'Apple\n![image](https://relay.example/media/pick.png)',
      );
      await close();
      await prefs.reload();
      await open(text: 'Next message');
      expect(prefs.rejectNextDraftWrite, isFalse);
      expect(
        ProviderScope.containerOf(
          tester.element(find.byType(ComposeBar)),
        ).read(composeDraftsProvider),
        hasLength(1),
      );
      await close();
    },
  );
}
