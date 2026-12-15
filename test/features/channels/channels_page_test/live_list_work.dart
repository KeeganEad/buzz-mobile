part of '../channels_page_test.dart';

class _StepChannelsNotifier extends _FakeNotifier {
  _StepChannelsNotifier(this.loads) : super(const [], load: null);

  final List<Future<List<Channel>> Function()> loads;
  int builds = 0;

  @override
  Future<List<Channel>> build() => loads[builds++]();

  void put(AsyncValue<List<Channel>> value) => state = value;
}

/// A live message republishes the channel list. Only the page body and the
/// changed row may rebuild; load, refresh and error states must still show.
void _liveListWorkTests(
  Widget Function({
    required List<Override> overrides,
    ConversationPaneController? pane,
  })
  buildTestable,
  List<Channel> testChannels,
) {
  Channel stream(String id, String name) => Channel(
    id: id,
    name: name,
    channelType: 'stream',
    visibility: 'open',
    description: '',
    createdBy: 'abc',
    createdAt: DateTime(2025),
    memberCount: 2,
    isMember: true,
  );

  testWidgets('a live message rebuilds only its own row, not the page', (
    tester,
  ) async {
    final pane = ConversationPaneController();
    addTearDown(pane.dispose);
    final general = stream('1', 'general');
    final random = stream('2', 'random');
    final ops = stream('3', 'ops');
    final notifier = _FakeNotifier([general, random, ops]);
    await tester.pumpWidget(
      buildTestable(
        pane: pane,
        overrides: [channelsProvider.overrideWith(() => notifier)],
      ),
    );
    await tester.pumpAndSettle();

    var pageBuilds = 0;
    final previous = debugOnRebuildDirtyWidget;
    addTearDown(() => debugOnRebuildDirtyWidget = previous);
    debugOnRebuildDirtyWidget = (element, builtOnce) {
      if (element.widget is ChannelsPage) pageBuilds++;
      previous?.call(element, builtOnce);
    };
    Widget row(String id) => tester.widget(find.byKey(ValueKey(id)));
    final before = {
      for (final id in ['1', '2', '3']) id: row(id),
    };

    notifier.replaceChannels([
      general.copyWith(lastMessageAt: DateTime.utc(2025, 1, 2)),
      random,
      ops,
    ]);
    await tester.pumpAndSettle();

    expect(pageBuilds, 0);
    expect(identical(row('1'), before['1']), isFalse);
    expect(identical(row('2'), before['2']), isTrue);
    expect(identical(row('3'), before['3']), isTrue);

    // A reused row still opens its channel through the current handler.
    await tester.tap(find.text('random'));
    await tester.pump();
    expect(pane.selectedId, '2');
    pane.clear();
    await tester.pumpAndSettle();

    // A row that leaves and returns is drawn from the current list.
    notifier.replaceChannels([general, random]);
    await tester.pumpAndSettle();
    expect(find.text('ops'), findsNothing);
    notifier.replaceChannels([general, random, ops.copyWith(name: 'ops-2')]);
    await tester.pumpAndSettle();
    expect(find.text('ops-2'), findsOneWidget);
    expect(pageBuilds, 0);
  });

  testWidgets('a cleanup tooltip counts down on an idle list', (tester) async {
    final temporary = Channel(
      id: '2',
      name: 'temporary',
      channelType: 'stream',
      visibility: 'open',
      description: '',
      createdBy: 'abc',
      createdAt: DateTime(2025),
      memberCount: 2,
      isMember: true,
      ttlDeadline: clock.now().add(const Duration(seconds: 61)),
    );
    final notifier = _FakeNotifier([stream('1', 'general'), temporary]);
    await tester.pumpWidget(
      buildTestable(overrides: [channelsProvider.overrideWith(() => notifier)]),
    );
    await tester.pumpAndSettle();
    String? tooltip() => tester
        .widget<Tooltip>(
          find.ancestor(
            of: find.byKey(const Key('channel-ephemeral-2')),
            matching: find.byType(Tooltip),
          ),
        )
        .message;
    expect(tooltip(), contains('in 2 minutes'));

    await tester.pump(const Duration(seconds: 2));
    expect(tooltip(), contains('in 1 minute.'));
  });

  final first = testChannels.take(2).toList();
  final second = [...first, stream('random', 'random')];
  const names = ['general', 'random'];
  const bannerMessages = [
    'Something went wrong. Check your connection.',
    'Server error (503). Try again later.',
  ];

  String snapshot(WidgetTester tester, ProviderContainer container) {
    final value = container.read(channelsProvider);
    final reveals = tester.widgetList<SkeletonReveal>(
      find.byType(SkeletonReveal),
    );
    return [
      'provider(data=${value.asData != null} loading=${value.isLoading} '
          'hasValue=${value.hasValue} hasError=${value.hasError})',
      'skeletonLoading=${[for (final r in reveals) r.loading]}',
      'banner=${find.text('Could not load channels').evaluate().length}',
      'retry=${find.text('Retry').evaluate().length}',
      'bannerMessage=${[for (final message in bannerMessages)
        if (find.text(message).evaluate().isNotEmpty) message]}',
      'refreshIndicator=${find.byType(BeeRefreshIndicator).evaluate().length}',
      'rows=${[for (final name in names)
        if (find.text(name).hitTestable().evaluate().isNotEmpty) name]}',
    ].join(' ');
  }

  Future<List<String>> run(
    WidgetTester tester,
    List<Future<List<Channel>> Function()> loads,
    Future<void> Function(
      _StepChannelsNotifier notifier,
      ProviderContainer container,
      Future<void> Function(String step) record,
    )
    steps,
  ) async {
    final notifier = _StepChannelsNotifier(loads);
    await tester.pumpWidget(
      buildTestable(overrides: [channelsProvider.overrideWith(() => notifier)]),
    );
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ChannelsPage)),
    );
    final out = <String>[];
    Future<void> record(String step) async {
      // Past the 2 s error grace timer, the skeleton reveal and a joining
      // row's grow-in.
      await tester.pump();
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      out.add('$step: ${snapshot(tester, container)}');
    }

    await steps(notifier, container, record);
    return out;
  }

  testWidgets('list refreshes and reloads keep rows and chrome current', (
    tester,
  ) async {
    final refresh = Completer<List<Channel>>();
    final out = await run(tester, [() async => first, () => refresh.future], (
      notifier,
      container,
      record,
    ) async {
      await record('data');
      // ref.invalidate keeps the previous value: AsyncData, isLoading.
      container.invalidate(channelsProvider);
      await record('refresh in flight');
      refresh.complete(second);
      await record('refreshed data');
      // A reload-style state keeps the value but is not AsyncData.
      notifier.put(const AsyncLoading<List<Channel>>());
      await record('reload with previous');
      notifier.put(AsyncData(first));
      await record('data again');
    });
    expect(out[0], contains('rows=[general]'));
    expect(out[1], contains('provider(data=true loading=true hasValue=true'));
    expect(out[1], contains('rows=[general]'));
    expect(out[2], contains('rows=[general, random]'));
    expect(out[3], contains('provider(data=false loading=true hasValue=true'));
    expect(out[3], contains('rows=[general, random]'));
    expect(out[4], contains('rows=[general]'));
    for (final step in out) {
      expect(step, contains('skeletonLoading=[false]'));
      expect(step, contains('banner=0'));
      expect(step, contains('refreshIndicator=1'));
    }
  });

  testWidgets('list errors show and clear with the list state', (tester) async {
    final out = await run(tester, [() => Future.error('Connection refused')], (
      notifier,
      container,
      record,
    ) async {
      await record('first load error');
      notifier.put(
        AsyncError(RelayException(503, 'unavailable'), StackTrace.empty),
      );
      await record('different error');
      notifier.put(AsyncData(first));
      await record('data');
      notifier.put(AsyncError('Connection refused', StackTrace.empty));
      await record('error with cached list');
      notifier.put(AsyncData(second));
      await record('data after error');
    });
    expect(out[0], contains('banner=1'));
    expect(
      out[0],
      contains('bannerMessage=[Something went wrong. Check your connection.]'),
    );
    expect(out[0], contains('refreshIndicator=0'));
    expect(
      out[1],
      contains('bannerMessage=[Server error (503). Try again later.]'),
    );
    expect(out[2], contains('banner=0'));
    expect(out[2], contains('refreshIndicator=1'));
    expect(out[2], contains('rows=[general]'));
    expect(out[3], contains('banner=0'));
    expect(out[3], contains('rows=[general]'));
    expect(out[4], contains('rows=[general, random]'));
  });
}
