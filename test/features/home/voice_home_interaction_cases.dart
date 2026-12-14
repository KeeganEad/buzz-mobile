part of 'voice_home_test.dart';

void _interactionCases() {
  testWidgets(
    'iPhone voice blur spans the route and leaves the controls clear',
    (tester) async {
      tester.view.physicalSize = const Size(440, 956);
      tester.view.devicePixelRatio = 1;
      tester.view.padding = const FakeViewPadding(top: 62, bottom: 34);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        await buildHome(
          startOnBriefing: true,
          speech: _HomeSpeech(),
          extraOverrides: [
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              _HomeRecorder.new,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final nativeBlur = find.byWidgetPredicate(
        (widget) =>
            widget is UiKitView &&
            widget.viewType == 'buzz/toast_layer' &&
            (widget.creationParams as Map?)?['blur'] == true,
      );
      await wakeAgent(tester);
      expect(nativeBlur, findsNothing);
      await tester.tap(find.byTooltip('Dock Honeypenny'));
      await tester.pumpAndSettle();
      await tester.dragFrom(const Offset(2, 210), const Offset(240, 0));
      await tester.pumpAndSettle();
      expect(find.text('General').hitTestable(), findsOneWidget);
      await wakeAgent(tester);
      expect(nativeBlur, findsOneWidget);
      expect(tester.getRect(nativeBlur), const Rect.fromLTWH(0, 0, 440, 956));
      expect(
        find.bySemanticsLabel('Finish voice command').hitTestable(),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('Dock Honeypenny'));
      await tester.pumpAndSettle();
      expect(nativeBlur, findsNothing);
      expect(find.text('General').hitTestable(), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets('the bee blurs Messages and Escape restores the same sheet', (
    tester,
  ) async {
    await tester.pumpWidget(
      await buildHome(
        startOnBriefing: true,
        speech: _HomeSpeech(),
        recorder: _HomeRecorder(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.dragFrom(const Offset(2, 210), const Offset(240, 0));
    await tester.pumpAndSettle();
    final channel = find.text('General');
    final original = tester.element(channel);
    final blur = find.byKey(const ValueKey('home-agent-blur'));
    await tester.drag(dock, const Offset(0, -24));
    await tester.pumpAndSettle();
    expect(blur, findsNothing);
    expect(channel.hitTestable(), findsOneWidget);
    await wakeAgent(tester);
    expect(tester.widget<BackdropFilter>(blur).enabled, isTrue);
    expect(tester.element(channel), same(original));
    expect(channel.hitTestable(), findsNothing);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(blur, findsNothing);
    expect(tester.element(channel.hitTestable()), same(original));
  });

  testWidgets('large briefing and voice answer scroll clear of the dock', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    tester.view.padding = const FakeViewPadding(top: 52, bottom: 30);
    addTearDown(tester.view.reset);
    final viewer = 'a' * 64;
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    captureSpokenReplies();
    await tester.pumpWidget(
      await buildHome(
        startOnBriefing: true,
        textScale: 1.6,
        disableAnimations: true,
        speech: speech,
        recorder: recorder,
        extraOverrides: [myPubkeyProvider.overrideWithValue(viewer)],
        loadBrief: () async => (
          date: clock.now(),
          messages: 500,
          authors: 30,
          mentions: 2,
          channels: {'channel': 400, 'other': 100},
          capped: true,
        ),
      ),
    );
    await tester.pumpAndSettle();
    ProviderScope.containerOf(tester.element(find.byType(HomePage)))
        .read(userCacheProvider.notifier)
        .put(UserProfile(pubkey: viewer, displayName: 'Kai'));
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup Kai!'), findsOneWidget);
    final summary = find.textContaining('at least 500 messages');
    expect(
      find.textContaining('#General was busiest in this sample.'),
      findsOneWidget,
    );
    final garden = find.byWidgetPredicate(
      (w) => w is CustomPaint && w.painter is BuzzMeadow,
    );
    final meadow = tester.element(garden);
    final gardenTop = tester.getTopLeft(garden).dy;
    final dockTop = tester.getTopLeft(dock).dy;
    expect(tester.getBottomLeft(summary).dy, greaterThan(dockTop));
    await tester.dragFrom(
      const Offset(120, 420),
      Offset(0, -tester.getSize(summary).height),
    );
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(summary).dy, lessThan(dockTop));
    await wakeAgent(tester);
    await _pauseAfterSpeech(tester, recorder);
    speech.result.complete('Give me a briefing');
    await tester.pumpAndSettle();
    final reply = find.descendant(
      of: find.byKey(const ValueKey('home-agent-face')),
      matching: summary,
    );
    expect(find.byKey(const ValueKey('home-agent-blur')), findsNothing);
    expect(tester.element(garden), same(meadow));
    expect(tester.getBottomLeft(reply).dy, greaterThan(gardenTop));
    await tester.dragFrom(
      Offset(120, gardenTop - 32),
      Offset(0, -tester.getBottomLeft(reply).dy),
    );
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(reply).dy, lessThan(gardenTop));
    await tester.tap(find.byTooltip('Dock Honeypenny'));
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(summary).dy, lessThan(dockTop));
  });

  testWidgets(
    'the bee settles at the center while the meadow follows the throw speed',
    (tester) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final speech = _HomeSpeech();
      await tester.pumpWidget(
        await buildHome(
          startOnBriefing: true,
          speech: speech,
          extraOverrides: [
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              _HomeRecorder.new,
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final bee = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is BuzzBee,
      );
      final garden = find.byWidgetPredicate(
        (w) => w is CustomPaint && w.painter is BuzzMeadow,
      );
      Offset camera() =>
          (tester.widget<CustomPaint>(garden).painter! as BuzzMeadow)
              .camera!
              .value;
      final rest = tester.getCenter(bee);
      await tester.drag(dock, const Offset(-8, -24));
      await tester.pumpAndSettle();
      expect(camera(), Offset.zero);
      expect(tester.getCenter(bee), rest);
      Future<({Offset bee, Offset garden, Offset header})> toss(int ms) async {
        await tester.timedDrag(
          dock,
          const Offset(-48, -96),
          Duration(milliseconds: ms),
          frequency: 120,
        );
        await tester.pump();
        expect(find.text('Listening…'), findsOneWidget);
        final release = tester.getCenter(bee);
        await tester.pump(const Duration(milliseconds: 180));
        final mid = tester.getCenter(bee);
        expect(mid.dy, lessThan(release.dy));
        expect(mid.dy, greaterThan(422));
        await tester.pump(const Duration(milliseconds: 360));
        final landed = tester.getCenter(bee);
        final atLanding = camera();
        expect(landed, const Offset(195, 422));
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.getCenter(bee), landed);
        // The meadow still has momentum well beyond the old 540 ms cutoff.
        expect(camera().dy, lessThan(atLanding.dy - 8));
        await tester.pumpAndSettle();
        expect(find.text('Listening…'), findsOneWidget);
        expect(find.byKey(const ValueKey('home-agent-blur')), findsNothing);
        final result = (
          bee: tester.getCenter(bee),
          garden: camera(),
          header: tester.getCenter(find.text('Listening…')),
        );
        await tester.tap(find.byTooltip('Dock Honeypenny'));
        await tester.pumpAndSettle();
        expect(camera(), Offset.zero);
        expect(tester.getCenter(bee), rest);
        return result;
      }

      final drag = await tester.startGesture(rest);
      await drag.moveBy(const Offset(-42, -90));
      await tester.pump();
      expect(tester.getCenter(bee), rest + const Offset(-42, -90));
      expect(camera().dy, lessThan(0));
      await drag.moveBy(const Offset(-250, -480));
      await tester.pump();
      expect(
        tester.getTopLeft(bee).dy,
        greaterThan(tester.getTopLeft(garden).dy),
      );
      await drag.cancel();
      await tester.pumpAndSettle();
      expect(camera(), Offset.zero);
      expect(tester.getCenter(bee), rest);
      final gentle = await toss(640);
      final fast = await toss(65);
      expect(fast.header, gentle.header);
      expect(gentle.garden.dy, lessThan(0));
      expect(fast.garden.dy, lessThan(gentle.garden.dy - 50));
      expect(fast.garden.dx, lessThan(gentle.garden.dx - 25));
      expect(fast.bee, const Offset(195, 422));
      expect(gentle.bee, fast.bee);
      expect(fast.bee.dy, greaterThan(tester.getTopLeft(garden).dy));
    },
  );

  testWidgets('the bee follows a pull and speaks search results in place', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    final spoken = captureSpokenReplies();
    final search = _HomeSearchRelay();
    await tester.pumpWidget(
      await buildHome(
        speech: speech,
        recorder: recorder,
        extraOverrides: [relaySessionProvider.overrideWith(() => search)],
      ),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);

    expect(find.text('Type'), findsNothing);
    expect(find.byType(TextField), findsNothing);
    await tester.tap(dock);
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup!'), findsOneWidget);
    await tester.drag(dock, const Offset(0, -24));
    await tester.pumpAndSettle();
    expect(find.text('Buzzzup!'), findsOneWidget);

    final bee = find.byWidgetPredicate(
      (widget) => widget is CustomPaint && widget.painter is BuzzBee,
    );
    final resting = tester.getCenter(bee);
    final pull = await tester.startGesture(tester.getCenter(dock));
    await pull.moveBy(const Offset(0, -75));
    await tester.pump();
    expect(tester.getCenter(bee).dy, lessThan(resting.dy));
    expect(find.byKey(const ValueKey('home-agent-blur')), findsNothing);
    expect(find.text('Listening…'), findsNothing);
    await pull.up();
    await tester.pumpAndSettle();
    expect(find.text('Honeypenny'), findsOneWidget);
    expect(find.text('Buzzzup!').hitTestable(), findsNothing);
    expect(find.text('Listening…'), findsOneWidget);

    await _pauseAfterSpeech(tester, recorder);
    speech.result.complete('Hey Honeypenny, could you search for Q4 Roadmap?');
    await tester.pumpAndSettle();
    expect(search.queries, ['Q4 Roadmap']);
    expect(find.byType(HomeLauncher), findsOneWidget);
    expect(find.byType(SearchPage), findsNothing);
    expect(find.textContaining(_HomeSearchRelay.hit.content), findsOneWidget);
    expect(spoken, ['I found one matching message in Buzz.']);
    final landing = await tester.startGesture(tester.getCenter(bee));
    await landing.moveBy(const Offset(0, 160));
    await tester.pump();
    await landing.up();
    await tester.pumpAndSettle();
    expect(tester.getCenter(bee), resting);
    expect(find.text('Buzzzup!').hitTestable(), findsOneWidget);
  });

  testWidgets('pulling down docks the bee and discards a late result', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    await tester.pumpWidget(
      await buildHome(speech: speech, recorder: recorder),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);

    await wakeAgent(tester);
    await _pauseAfterSpeech(tester, recorder);
    await tester.drag(
      find.byKey(const ValueKey('home-agent-face')),
      const Offset(0, 160),
    );
    speech.result.complete('Could you show me the activity, please?');
    await tester.pumpAndSettle();

    expect(find.text('Buzzzup!'), findsOneWidget);
    expect(find.byType(ActivityPage), findsNothing);
    await tester.tap(find.byTooltip('Open Messages'));
    await tester.pumpAndSettle();
    expect(find.byType(HomeLauncher), findsNothing);
    expect(find.text('General'), findsOneWidget);
  });

  for (final reduceMotion in [false, true]) {
    testWidgets('the listening bee respects Reduce Motion ($reduceMotion)', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(390, 844);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const appLinksEvents = MethodChannel('com.llfbandit.app_links/events');
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        appLinksEvents,
        (_) async => null,
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          appLinksEvents,
          null,
        ),
      );
      final recorder = _HomeRecorder();
      final speech = _HomeSpeech();
      await tester.pumpWidget(
        await buildHome(
          speech: speech,
          recorder: recorder,
          disableAnimations: reduceMotion,
        ),
      );
      await tester.pumpAndSettle();
      await openLauncher(tester);
      await wakeAgent(tester);
      final bee = find.byWidgetPredicate(
        (widget) => widget is CustomPaint && widget.painter is BuzzBee,
      );
      Future<List<int>> pixels(Finder target) async {
        final recorder = ui.PictureRecorder();
        tester
            .widget<CustomPaint>(target)
            .painter!
            .paint(Canvas(recorder), tester.getSize(target));
        final picture = recorder.endRecording();
        final image = picture.toImageSync(160, 120);
        final bytes = await tester.runAsync(() => image.toByteData());
        image.dispose();
        picture.dispose();
        return bytes!.buffer.asUint8List();
      }

      // The microphone animation must leave the tap target centered.
      await tester.pump(const Duration(milliseconds: 1950));
      final meter = find.byKey(const ValueKey('home-voice-meter'));
      final silence = await pixels(meter);
      recorder.amplitude.add(.036);
      expect(listEquals(silence, await pixels(meter)), reduceMotion);
      recorder.amplitude.add(0.75);
      final before = await pixels(bee);
      final start = tester.getCenter(bee);
      await tester.pump(const Duration(milliseconds: 170));
      final after = await pixels(bee);
      expect(start, const Offset(195, 422));
      expect(tester.getCenter(bee), start);
      expect(find.byKey(const ValueKey('home-agent-blur')), findsNothing);
      expect(find.text('Listening…'), findsOneWidget);
      await tester.tap(bee);
      await tester.pump();
      expect(find.text('Thinking…'), findsOneWidget);
      speech.result.complete('');
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(listEquals(before, after), reduceMotion);
    });
  }

  testWidgets('a second phrase restarts the short pause after clear speech', (
    tester,
  ) async {
    final speech = _HomeSpeech();
    final recorder = _HomeRecorder();
    await tester.pumpWidget(
      await buildHome(speech: speech, recorder: recorder),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await wakeAgent(tester);
    for (var i = 0; i < 4; i++) {
      await tester.pump(const Duration(milliseconds: 80));
      recorder.amplitude.add(.12);
    }
    await tester.pump(const Duration(milliseconds: 480));
    recorder.amplitude.add(.09);
    await tester.pump(const Duration(milliseconds: 599));
    expect(find.text('Listening…'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pump();
    expect(find.text('Thinking…'), findsOneWidget);
    speech.result.complete('');
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final started in [false, true]) {
    testWidgets(
      'interrupt waits for native stop and ignores late Nova audio (playing: $started)',
      (tester) async {
        final speech = _HomeSpeech();
        final audio = StreamController<List<int>>();
        final stopped = Completer<void>();
        final calls = <String>[];
        var captures = 0;
        var cancelled = false;
        const voice = MethodChannel('buzz/home_speech');
        binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, (
          call,
        ) async {
          calls.add(call.method);
          if (call.method == 'stop') await stopped.future;
          return true;
        });
        addTearDown(() {
          binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, null);
        });
        await tester.pumpWidget(
          await buildHome(
            startOnBriefing: true,
            extraOverrides: [
              deviceTranscriptionProvider.overrideWithValue(
                () => captures == 0 ? speech : _HomeSpeech(),
              ),
              homeVoiceRecorderFactoryProvider.overrideWithValue(() {
                captures++;
                return _HomeRecorder();
              }),
              homeConversationProvider.overrideWithValue(
                (_, _, {previousLookup, result}) async => (
                  action: HomeConversationAction.reply,
                  text: 'The review is Thursday.',
                  query: null,
                ),
              ),
              homeNovaSpeechProvider.overrideWithValue((_, abort) {
                unawaited(abort.then((_) => cancelled = true));
                return audio.stream;
              }),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await wakeAgent(tester);
        await tester.tap(find.bySemanticsLabel('Finish voice command'));
        speech.result.complete('When is the review?');
        await tester.pumpAndSettle();
        if (started) {
          audio.add(List.filled(1920, 0));
          await tester.pumpAndSettle();
        }
        expect(find.text(started ? 'Speaking…' : 'Replying…'), findsOneWidget);
        await tester.tap(find.bySemanticsLabel('Interrupt reply and talk'));
        await tester.pumpAndSettle();
        expect(cancelled, isTrue);
        expect(captures, 1);
        expect(calls.last, 'stop');
        expect(find.text('Listening…'), findsNothing);
        stopped.complete();
        await tester.pumpAndSettle();
        expect(captures, 2);
        expect(find.text('Listening…'), findsOneWidget);
        expect(find.text('The review is Thursday.'), findsOneWidget);
        audio.add(List.filled(3200, 0));
        unawaited(audio.close());
        await tester.pumpAndSettle();
        expect(calls, [
          if (started) ...['beginNova', 'appendNova'],
          'stop',
        ]);
        expect(captures, 2);
        expect(find.text('Listening…'), findsOneWidget);
        await tester.tap(find.byTooltip('Dock Honeypenny'));
        await tester.pumpAndSettle();
      },
    );
  }

  testWidgets('the agent waits for speech setup and accepts tap to finish', (
    tester,
  ) async {
    final preparation = Completer<void>();
    final speech = _HomeSpeech(preparation: preparation);
    await tester.pumpWidget(
      await buildHome(speech: speech, recorder: _HomeRecorder()),
    );
    await tester.pumpAndSettle();
    await openLauncher(tester);
    await tester.drag(dock, const Offset(0, -155));
    await tester.pumpAndSettle();

    expect(find.text('Getting ready…'), findsOneWidget);
    expect(find.text('Listening…'), findsNothing);
    preparation.complete();
    await tester.pumpAndSettle();

    expect(find.text('Listening…'), findsOneWidget);
    await tester.tap(find.bySemanticsLabel('Finish voice command'));
    await tester.pumpAndSettle();
    expect(find.text('Thinking…'), findsOneWidget);

    speech.result.complete('Could you show me the activity, please?');
    await tester.pumpAndSettle();
    expect(find.byType(ActivityPage), findsOneWidget);
  });

  testWidgets(
    'Honeypenny answers from a lookup and carries context into a follow-up',
    (tester) async {
      final speech = List.generate(4, (_) => _HomeSpeech());
      final recorder = List.generate(4, (_) => _HomeRecorder());
      var captures = 0;
      final delivered = Completer<bool>();
      final audio = StreamController<List<int>>();
      addTearDown(() async {
        if (!audio.isClosed) await audio.close();
      });
      final playback = <String>[];
      final search = _HomeSearchRelay();
      final sentToNova = <String>[];
      const question = 'What should I look for in Buzz?';
      const answer = 'The team has a roadmap review scheduled for Thursday.';
      const followUpAnswer = 'Thursday.';
      const voice = MethodChannel('buzz/home_speech');
      binding.defaultBinaryMessenger.setMockMethodCallHandler(voice, (
        call,
      ) async {
        playback.add(call.method);
        return switch (call.method) {
          'beginNova' || 'appendNova' => true,
          'finishNova' => delivered.future,
          _ => null,
        };
      });
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          voice,
          null,
        ),
      );
      await tester.pumpWidget(
        await buildHome(
          extraOverrides: [
            relaySessionProvider.overrideWith(() => search),
            homeShareRelayContextProvider.overrideWithValue(true),
            deviceTranscriptionProvider.overrideWithValue(
              () => speech[captures],
            ),
            homeVoiceRecorderFactoryProvider.overrideWithValue(
              () => recorder[captures++],
            ),
            homeNovaSpeechProvider.overrideWithValue((text, _) {
              sentToNova.add(text);
              return text == question
                  ? audio.stream
                  : Stream.value(List.filled(3200, 0));
            }),
            homeConversationProvider.overrideWithValue((
              messages,
              _, {
              previousLookup,
              result,
            }) async {
              if (messages.length == 1) {
                expect(
                  messages.single.content,
                  'Can you look something up for me?',
                );
                return (
                  action: HomeConversationAction.clarify,
                  text: question,
                  query: null,
                );
              }
              if (result != null) {
                expect(result.lookup.query, 'next quarter roadmap');
                expect(result.excerpts, [_HomeSearchRelay.hit.content]);
                return (
                  action: HomeConversationAction.reply,
                  text: answer,
                  query: null,
                );
              }
              if (messages.length == 5) {
                expect(messages[3].content, answer);
                expect(messages.last.content, 'What day did they say?');
                expect(previousLookup, (
                  action: HomeConversationAction.search,
                  query: 'next quarter roadmap',
                ));
                return (
                  action: HomeConversationAction.reply,
                  text: followUpAnswer,
                  query: null,
                );
              }
              expect(messages[1], (role: 'assistant', content: question));
              expect(messages.last.content, 'The roadmap for next quarter.');
              return (
                action: HomeConversationAction.search,
                text: '',
                query: 'next quarter roadmap',
              );
            }),
          ],
        ),
      );
      await tester.pumpAndSettle();
      await openLauncher(tester);
      await wakeAgent(tester);

      await tester.tap(find.bySemanticsLabel('Finish voice command'));
      speech[0].result.complete('Can you look something up for me?');
      await tester.pumpAndSettle();

      expect(find.text(question), findsOneWidget);
      expect(playback, isEmpty);
      expect(find.text('Replying…'), findsOneWidget);
      expect(find.text('Speaking…'), findsNothing);
      audio.add(List.filled(1919, 0));
      await tester.pump();
      expect(playback, isEmpty);
      audio.add([0]);
      await tester.pumpAndSettle();
      expect(playback, ['beginNova', 'appendNova']);
      expect(find.text('Speaking…'), findsOneWidget);
      expect(find.text('Listening…'), findsNothing);
      expect(find.text('Send to Bestie'), findsNothing);
      unawaited(audio.close());
      await tester.pumpAndSettle();
      expect(playback.last, 'finishNova');
      expect(find.text('Listening…'), findsNothing);
      delivered.complete(true);
      await tester.pumpAndSettle();

      expect(find.text('Listening…'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Finish voice command'));
      speech[1].result.complete('The roadmap for next quarter.');
      await tester.pumpAndSettle();
      expect(search.queries, ['next quarter roadmap']);
      expect(find.byType(HomeLauncher), findsOneWidget);
      expect(find.byType(SearchPage), findsNothing);
      expect(find.textContaining(_HomeSearchRelay.hit.content), findsOneWidget);
      expect(sentToNova, [question, answer]);
      expect(find.text('Listening…'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Finish voice command'));
      speech[2].result.complete('What day did they say?');
      await tester.pumpAndSettle();
      expect(sentToNova, [question, answer, followUpAnswer]);
      expect(playback, isNot(contains('speak')));
      expect(find.text('Listening…'), findsOneWidget);
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      expect(find.text('Listening…'), findsNothing);
      expect(find.text(followUpAnswer), findsOneWidget);
    },
  );
}
