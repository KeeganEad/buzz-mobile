part of 'catch_up_page_test.dart';

class _ReactionRelay extends RelaySessionNotifier {
  _ReactionRelay({this.serveThreadWindow = false});
  final bool serveThreadWindow;
  Future<int>? nextDescendantCount;
  Future<List<NostrEvent>>? parentResponse;

  void setStatus(SessionStatus status) => state = SessionState(status: status);
  final parentEvents = <NostrEvent>[];
  final parents = <NostrFilter>[];
  final queries = <List<NostrFilter>>[];
  final observers = <void Function(NostrEvent)>[];
  void Function() observe(void Function(NostrEvent) listener) {
    observers.add(listener);
    return () => observers.remove(listener);
  }

  @override
  SessionState build() => const SessionState(status: SessionStatus.connected);

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    queries.add(filters);
    final filter = filters.first;
    if (serveThreadWindow &&
        filter.extensions['include_summaries'] == true &&
        filter.tags['#h']?.single == 'mobile' &&
        filter.until == 50 &&
        filter.extensions['before_id'] == '${root.substring(0, 63)}a') {
      NostrEvent row(
        String id,
        int kind,
        List<List<String>> tags,
        String content,
      ) => NostrEvent(
        id: id,
        pubkey: author,
        createdAt: 50,
        kind: kind,
        tags: tags,
        content: content,
        sig: '',
      );
      final total = await nextDescendantCount ?? 5;
      return [
        row(root, EventKind.streamMessage, const [
          ['h', 'mobile'],
        ], 'Opener'),
        row(
          'summary',
          EventKind.channelThreadSummary,
          const [
            ['e', root],
          ],
          '{"reply_count":2,"descendant_count":$total,"last_reply_at":100,"participants":[]}',
        ),
        row('bounds', EventKind.channelWindowBounds, [
          ['d', 'mobile:50:${filter.extensions['before_id']}'],
        ], '{"has_more":false,"next_cursor":null}'),
      ];
    }
    return const [];
  }

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    parents.add(filter);
    return await parentResponse ?? parentEvents;
  }

  void deliver(String channel, NostrEvent event) {
    for (final observer in observers) {
      observer(event);
    }
  }
}

class _Reactions extends Fake implements ChannelActions {
  String? target;
  @override
  Future<void> addReaction(
    String eventId,
    String emoji, {
    required String targetAuthor,
  }) async {
    target = eventId;
  }
}

class _Channels extends ChannelsNotifier {
  @override
  bool hasCompleteUnreadWindow(String id) => completeWindow;
  _Channels({
    this.extraChannel = false,
    this.forum = false,
    this.includeDm = false,
    this.groupDm = false,
    this.completeWindow = true,
  });
  final bool includeDm, groupDm, completeWindow;
  final bool extraChannel;
  final bool forum;
  ObservedUnreadEvent? incoming;
  void deliver(ObservedUnreadEvent event) {
    incoming = event;
    state = AsyncData([...state.requireValue]);
  }

  List<String> get names => [
    'mobile',
    'Walkthrough prep',
    if (extraChannel) 'design',
    if (includeDm) 'DM',
  ];

  @override
  Future<List<Channel>> build() async => [
    for (final name in names)
      Channel(
        id: name,
        name: name,
        channelType: name == 'DM'
            ? 'dm'
            : forum && name == 'mobile'
            ? 'forum'
            : 'stream',
        participantPubkeys: name == 'DM'
            ? [root, author, if (groupDm) 'other']
            : [],
        visibility: 'private',
        description: '',
        createdBy: author,
        createdAt: DateTime(2026),
        memberCount: 2,
        isMember: true,
        labels: name == 'Walkthrough prep' ? ['buzz.solo'] : [],
      ),
  ];

  ObservedUnreadEvent _addressed(String id) {
    final event = NostrEvent(
      id: id,
      pubkey: author,
      createdAt: 99,
      kind: 9,
      tags: [
        ['h', 'mobile'],
        ['e', root, '', 'reply'],
      ],
      content: id,
      sig: '',
    );
    return ObservedUnreadEvent(
      id: id,
      createdAt: event.createdAt,
      rootId: root,
      highPriority: true,
      countsTowardBadge: true,
      activityEvent: event,
      recapEvent: event,
    );
  }

  @override
  Map<String, Map<String, ObservedUnreadEvent>>
  get observedUnreadEventsByChannel => {
    for (final name in names)
      name: {
        if (name == 'mobile')
          for (final id in ['mention', 'reply']) id: _addressed(id),
        if (name == 'Walkthrough prep' && incoming != null)
          incoming!.id: incoming!,
        if (name == 'design' || name == 'Walkthrough prep' || name == 'DM')
          'earlier': ObservedUnreadEvent(
            id: 'earlier',
            createdAt: 90,
            rootId: null,
            highPriority: false,
            countsTowardBadge: false,
            channelCatchUp: name != 'DM',
            recapEvent: NostrEvent(
              id: 'earlier',
              pubkey: name == 'DM' && !groupDm ? author : 'other',
              createdAt: 90,
              kind: 9,
              tags: [
                ['h', name],
              ],
              content: 'Earlier $name message',
              sig: '',
            ),
          ),
        name: ObservedUnreadEvent(
          id: name,
          createdAt: 100,
          rootId: null,
          highPriority: false,
          countsTowardBadge: false,
          channelCatchUp: name != 'DM',
          recapEvent: NostrEvent(
            id: name,
            pubkey: author,
            createdAt: 100,
            kind: 9,
            tags: [
              ['h', name],
              if (name == 'design') ['p', author],
            ],
            content: 'Update in $name',
            sig: '',
          ),
        ),
      },
  };
}

class _Reads extends ReadStateNotifier {
  @override
  ReadStateState build() => const ReadStateState(
    isReady: true,
    pubkey: 'reader',
    contexts: {},
    version: 0,
  );

  @override
  void markContextRead(
    String contextId,
    int unixTimestamp, {
    bool clearForcedMessages = false,
    bool explicit = false,
    bool fromReadingDwell = false,
  }) {
    state = state.copyWithContext(contextId, unixTimestamp);
  }
}

class _LoadedTimeline extends ChannelMessagesNotifier {
  _LoadedTimeline(super.channelId, this.events);
  final List<NostrEvent> events;
  @override
  AsyncValue<List<NostrEvent>> build() {
    ref.watch(relaySessionProvider.select((session) => session.status));
    ref.onResume(() => resumes++);
    return AsyncData(events);
  }

  int resumes = 0;

  /// Delivers history late, as a relay does after the chat opens.
  void deliver(List<NostrEvent> events) => state = AsyncData(events);
}
