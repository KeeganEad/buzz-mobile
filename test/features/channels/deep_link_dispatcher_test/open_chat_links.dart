part of '../deep_link_dispatcher_test.dart';

Future<void> _openChatLinks(WidgetTester tester) async {
  final (open, navigator) = await _pumpChannelLinks(tester);
  open(_channelLink);
  await tester.pumpAndSettle();
  final channelPage = tester.element(find.byType(ChannelDetailPage));
  final message = find.text('Post 0').hitTestable();
  expect(message, findsNothing);

  open('$_messageLink&id=$_rootId');
  await tester.pumpAndSettle();
  expect(message, findsOneWidget);
  expect(tester.element(find.byType(ChannelDetailPage)), same(channelPage));

  final list = find.byKey(const ValueKey('channel-message-list'));
  await tester.drag(list, const Offset(0, -4500));
  await tester.pumpAndSettle();
  expect(find.text('Post 29').hitTestable(), findsOneWidget);
  expect(message, findsNothing);
  _linkMessagesOf(tester).insert('new-post', 1120, 'Live post');
  await tester.pump(); // Queue the arrival scroll before opening the link.
  open('$_messageLink&id=$_rootId');
  await tester.pumpAndSettle();
  expect(message, findsOneWidget);
  expect(tester.element(find.byType(ChannelDetailPage)), same(channelPage));

  // iOS delivers this tap through a native platform view.
  if (defaultTargetPlatform == TargetPlatform.android) {
    await tester.tap(find.byKey(const ValueKey('channel-jump-to-latest')));
    await tester.pumpAndSettle();
    expect(find.text('Live post').hitTestable(), findsOneWidget);
  }

  final threadLink = '$_messageLink&id=$_replyId&thread=$_rootId';
  for (var i = 0; i < 2; i++) {
    open(threadLink);
    await tester.pumpAndSettle();
    expect(find.byType(ThreadDetailPage), findsOneWidget);
    expect(find.text('Linked reply').hitTestable(), findsOneWidget);
    navigator.pop();
    await tester.pumpAndSettle();
    expect(tester.element(find.byType(ChannelDetailPage)), same(channelPage));
  }

  navigator.pop();
  await tester.pumpAndSettle();
  expect(find.text('Start'), findsOneWidget);
}
