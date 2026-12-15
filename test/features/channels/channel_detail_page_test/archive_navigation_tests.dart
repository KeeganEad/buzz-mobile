part of '../channel_detail_page_test.dart';

void archiveNavigationTests() {
  testWidgets('archiving from settings returns to the list before the relay '
      'answers, and its answer moves nothing', (tester) async {
    final archive = Completer<void>();
    await tester.pumpWidget(
      _buildTestable(
        toastHost: true,
        messages: const [],
        huddleCurrentPubkey: 'self',
        members: [
          ChannelMember(
            pubkey: 'self',
            role: 'owner',
            joinedAt: DateTime(2025),
          ),
        ],
        createChannelActions: (ref) =>
            _FakeChannelActions(ref, onArchiveChannel: (_) => archive.future),
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute<void>(
                  builder: (_) => ChannelDetailPage(channel: _testChannel),
                ),
              ),
              child: const Text('Open conversation'),
            ),
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Open conversation'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('channel-header-settings-trigger')),
    );
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(
      find.text('Archive conversation').hitTestable(),
      200,
      scrollable: find.descendant(
        of: find.byKey(const ValueKey('channel-details-page-list')),
        matching: find.byType(Scrollable),
      ),
    );
    await tester.tap(find.text('Archive conversation'));
    await tester.pump();
    await tester.pump(const Duration(seconds: 1));

    expect(find.byType(ChannelDetailsPage), findsNothing);
    expect(find.byType(ChannelDetailPage), findsNothing);
    expect(find.text('Open conversation'), findsOneWidget);
    expect(find.text('Conversation archived'), findsOneWidget);

    archive.complete();
    await tester.pump(const Duration(seconds: 7));
    expect(tester.takeException(), isNull);
    expect(find.text('Open conversation'), findsOneWidget);
  });
}
