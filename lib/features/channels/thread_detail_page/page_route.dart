part of '../thread_detail_page.dart';

/// Full-screen thread detail page.
///
/// Shows the thread head message, direct replies, typing indicators scoped to
/// the thread, and a compose bar for replying.
class ThreadDetailPage extends StatelessWidget {
  final TimelineMessage threadHead;
  final bool headFromSavedPage;
  final List<TimelineMessage> allMessages;
  final String channelId;
  final String? currentPubkey;
  final bool isMember;
  final bool isArchived;
  final String? initialMessageId;
  final bool focusComposer;

  /// Overrides the tail jump only in deterministic lazy-layout tests.
  @visibleForTesting
  final bool Function()? jumpThreadTailForTesting;

  const ThreadDetailPage({
    super.key,
    required this.threadHead,
    this.headFromSavedPage = false,
    required this.allMessages,
    required this.channelId,
    required this.currentPubkey,
    required this.isMember,
    required this.isArchived,
    this.initialMessageId,
    this.focusComposer = false,
    this.jumpThreadTailForTesting,
  });

  // A keyboard raised by a thread pushed above must not rebuild this one.
  @override
  Widget build(BuildContext context) =>
      CoveredRouteKeyboardInsets(child: _ThreadDetailView(this));
}

/// A thread's page. [channelTimeline] is the page it was opened over when that
/// page shows the thread's channel, so the title returns there.
class ThreadPageRoute<T> extends ConversationPageRoute<T> {
  ThreadPageRoute({required super.builder, this.channelTimeline});

  final Route<Object?>? channelTimeline;
}

/// Opens [thread] over the page at [context], unless covering that page
/// would end a voice note being recorded.
Future<void> pushThreadPage(BuildContext context, ThreadDetailPage thread) {
  if (!mayCoverConversation(context)) return Future.value();
  final below = ModalRoute.of(context);
  final overChannel = ProviderScope.containerOf(
    context,
    listen: false,
  ).read(openChannelRoutesProvider).showsTimeline(thread.channelId, below);
  return Navigator.of(context).push(
    ThreadPageRoute<void>(
      builder: (_) => thread,
      channelTimeline: overChannel ? below : null,
    ),
  );
}
