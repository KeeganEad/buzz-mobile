part of 'channels_provider_test.dart';

/// What a test can change while an unread catch-up is in flight.
typedef _CatchUpWorld = ({
  _RootLookupRelay relay,
  ProviderContainer container,
  _ReadyReadState reads,
  _TestFollows follows,
  _TestMutes mutes,
  void Function() dispose,
});

void _slicedCatchUpCases() {
  // A large unread catch-up is worked out a slice at a time, with the event
  // loop running in between, and applied in one go. Whatever lands between
  // two slices must leave what the same thing landing before the response
  // leaves, and nothing may show until the whole response is applied. The
  // reader's own threads are the exception: the response's are saved in the
  // turn it lands, as they were when it was applied in one go. So a live
  // reply in one of them must leave what it leaves landing just after the
  // response is applied, and a catch-up retired between two slices leaves
  // them saved.
  group('a catch-up worked out in slices', () {
    const stream = _channelA;
    const other = _channelB;
    const dm = _channelD;
    const joined = '66666666-6666-4666-8666-666666666666';
    // Set for each test, not when the tests are declared: the fixture is
    // dated from the moment its test starts.
    late int now;
    // The root lookup answers for IDs that start with `a`: the reader's own
    // posts, older than this window.
    final mine = 'a' * 64;
    final theirs = 'b' * 64;
    final ownRoot = 'c' * 64;
    // A thread the reader replies to in this window, and a thread started
    // in it by someone else.
    final joinedThread = 'e' * 64;
    final theirRoot = 'f' * 64;
    NostrEvent post(
      String id,
      String channel,
      int age, {
      String pubkey = 'alice',
      String? replyTo,
      List<List<String>> tags = const [],
      int kind = EventKind.streamMessage,
    }) => NostrEvent(
      id: id,
      pubkey: pubkey,
      createdAt: now - age,
      kind: kind,
      tags: [
        ['h', channel],
        if (replyTo != null) ['e', replyTo, '', 'root'],
        if (replyTo != null) ['e', replyTo, '', 'reply'],
        ...tags,
      ],
      content: id,
      sig: '',
    );
    // A deletion in the stream, or with a null [channel] one that names no
    // chat, as the removal of a reaction can be.
    NostrEvent deletion(
      String target,
      int age, {
      int kind = EventKind.deletion,
      String? channel = stream,
      String? id,
      List<String> also = const [],
    }) => NostrEvent(
      id: id ?? 'delete $target',
      pubkey: 'alice',
      createdAt: now - age,
      kind: kind,
      tags: [
        if (channel != null) ['h', channel],
        ['e', target],
        for (final other in also) ['e', other],
      ],
      content: '',
      sig: '',
    );
    const mention = [
      ['p', 'me'],
    ];
    const quiet = [
      ['audience', 'agents'],
    ];
    const toChannel = [
      ['broadcast', '1'],
    ];
    late NostrEvent signed;
    late NostrEvent named;
    late List<NostrEvent> events;
    setUp(() {
      now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      // Signed, so they can be a chat's latest activity. A deletion in
      // another chat names the newer one, which then cannot be.
      signed = _signedPost(now - 38, channel: dm, key: _aliceKey);
      named = _signedPost(now - 37, channel: dm, key: _aliceKey);
      events = [
        post('plain', stream, 50),
        post('mention', stream, 49, tags: mention),
        post('reply to mine', stream, 48, replyTo: mine),
        post('reply to theirs', stream, 47, replyTo: theirs),
        post('doomed', stream, 46, tags: mention),
        post('gone', stream, 45, tags: mention),
        deletion('gone', 44),
        post(theirRoot, stream, 43),
        post('reply to their root', stream, 42, replyTo: theirRoot),
        post(ownRoot, stream, 41, pubkey: 'me'),
        post('own reply', stream, 40, pubkey: 'me', replyTo: joinedThread),
        // The chat's newest post that counts, and only while its thread does.
        post('reply to own', stream, 39, replyTo: ownRoot),
        post('other plain', other, 50),
        post('other reply to theirs', other, 41, replyTo: theirs),
        post('dm', dm, 50),
        signed,
        named,
        deletion(named.id, 36),
      ];
    });
    tearDown(() => SharedPreferences.setMockInitialValues({}));

    // Runs the catch-up over [events]. With [slice] it is worked out that
    // many events at a time. [act] runs at pause [at], or while the request
    // is still out when [at] is null, or with [afterApplied] once the response
    // has been applied in one go. [first] runs while the request is out,
    // before any of that. Returns what the reader ends up with,
    // how many pauses came before anything was applied, and how often the
    // channel list was published from the response on.
    Future<({String state, int planPauses, int published})> run({
      int? slice,
      int? at,
      FutureOr<void> Function(_CatchUpWorld world)? act,
      bool everyPause = false,
      bool afterApplied = false,
      void Function(_CatchUpWorld world)? first,
    }) async {
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final relay =
          _RootLookupRelay(
              events,
              channelTypes: const {stream: 'stream', other: 'stream', dm: 'dm'},
            )
            // Leaves each chat's latest time to what the catch-up records.
            ..latestBatchError = RelayException(
              503,
              '{"error":"query timed out"}',
            )
            ..pauseNextUnreadCatchUpQuery();
      final reads = _ReadyReadState();
      final follows = _TestFollows();
      final mutes = _TestMutes();
      final container = _buildContainer(
        session: relay,
        mutes: mutes,
        follows: follows,
        overrides: [
          readStateProvider.overrideWith(() => reads),
          savedPrefsProvider.overrideWithValue(prefs),
        ],
      );
      final configuredSlice = debugUnreadCatchUpSlice;
      final configuredPause = debugUnreadCatchUpPause;
      var disposed = false;
      void dispose() {
        if (disposed) return;
        disposed = true;
        container.dispose();
      }

      // A run ends with its container gone and the hooks as it found them.
      // A container left alive keeps real retry timers, and the catch-ups
      // they start would pause on a later run's hook.
      try {
        final world = (
          relay: relay,
          container: container,
          reads: reads,
          follows: follows,
          mutes: mutes,
          dispose: dispose,
        );
        var published = 0;
        container.listen(channelsProvider, (_, _) => published++);
        await container.read(channelsProvider.future);
        await relay.nextUnreadCatchUpQueryStarted;
        await _settle();
        ChannelsNotifier notifier() =>
            container.read(channelsProvider.notifier);
        expect(notifier().observedUnreadEventsByChannel, isEmpty);

        debugUnreadCatchUpSlice = slice ?? configuredSlice;
        var pauses = 0;
        var planPauses = 0;
        final early = <int>[];
        final unsavedAt = <int>[];
        var acted = false;
        late int publishedAtResponse;
        debugUnreadCatchUpPause = () async {
          // Off the catch-up's own stack, as a timer would be.
          await null;
          if (disposed) return;
          pauses++;
          final applied = notifier().observedUnreadEventsByChannel.isNotEmpty;
          if (!applied) {
            planPauses++;
            // Nothing of the response shows, or is kept, before all of it is.
            // Noted rather than expected here: the catch-up would catch it.
            if (!acted &&
                (published != publishedAtResponse ||
                    notifier().latestObservedByChannel.isNotEmpty ||
                    container
                        .read(threadFollowsProvider)
                        .channelByRoot
                        .isNotEmpty)) {
              early.add(pauses);
            }
            // The one exception: the reader's own threads in the response
            // are saved in the turn it lands, before the first pause.
            if (!acted &&
                !(prefs.getString('buzz-thread-authored.v1:me') ?? '').contains(
                  ownRoot,
                )) {
              unsavedAt.add(pauses);
            }
          }
          if (act != null && (everyPause ? !applied : pauses == at)) {
            acted = true;
            await act(world);
          }
        };
        if (first != null) {
          first(world);
          await _settle();
        }
        if (at == null && act != null && !afterApplied) {
          await act(world);
          await _settle();
        }
        publishedAtResponse = published;
        // Held, so [act] lands where the pauses after a sliced plan fall:
        // after the response is applied and before the older roots answer.
        if (afterApplied) relay.hold = Completer<void>();
        relay.resumePausedUnreadCatchUpQuery();
        await _settle();
        if (afterApplied) {
          expect(notifier().observedUnreadEventsByChannel, isNotEmpty);
          await act!(world);
          await _settle();
          relay.hold!.complete();
        }
        await _settle();
        expect(early, isEmpty, reason: 'pauses that saw part of the response');
        expect(
          unsavedAt,
          isEmpty,
          reason: "pauses that found the reader's own threads unsaved",
        );
        if (disposed) {
          return (state: 'gone', planPauses: planPauses, published: 0);
        }

        final channels = container.read(channelsProvider).value ?? const [];
        final observed = notifier().observedUnreadEventsByChannel;
        final lit = computeChannelListHighlights(
          channels: channels,
          readState: container.read(readStateProvider),
          channelsNotifier: notifier(),
        );
        final state = [
          for (final channel in channels) ...[
            '${channel.name} bold=${lit.rowUnread.contains(channel.id)} '
                'dot=${lit.attention.contains(channel.id)} '
                'last=${switch (channel.lastMessageAt) {
                  final at? => now - at.millisecondsSinceEpoch ~/ 1000,
                  null => null,
                }} '
                'observed=${notifier().latestObservedByChannel[channel.id]} '
                'window=${notifier().hasCompleteUnreadWindow(channel.id)} '
                'latest=${switch (notifier().activityFor(channel.id).at) {
                  final at? => now - at,
                  null => 'none',
                }}',
            for (final unread
                in observed[channel.id]?.values ??
                    const <ObservedUnreadEvent>[])
              '  ${unread.id} root=${unread.rootId} '
                  'mention=${unread.highPriority} attention=${unread.attention} '
                  'badge=${unread.countsTowardBadge} '
                  'activity=${unread.activityEvent != null}',
          ],
          'unlisted=${observed.keys.toSet().difference({for (final channel in channels) channel.id})}',
          'activity=${[for (final event in notifier().observedActivityEvents(channels)) event.id]}',
          'threads=${[for (final MapEntry(key: root, value: channel) in follows.notedChannelByRoot.entries) '${root[0]}:${channel[0]}']..sort()}',
          for (final key in prefs.getKeys().toList()..sort())
            if (key.startsWith('buzz-thread-')) '$key=${prefs.getString(key)}',
          'lookups=${relay.attempts} ${relay.lookedUp.toList()..sort()}',
        ].join('\n');
        return (
          state: state,
          planPauses: planPauses,
          published: published - publishedAtResponse,
        );
      } finally {
        debugUnreadCatchUpSlice = configuredSlice;
        debugUnreadCatchUpPause = configuredPause;
        dispose();
      }
    }

    const ordinary = 'mention=false attention=false badge=false activity=false';
    const mentioned = 'mention=true attention=true badge=true activity=true';
    const threadReply = 'mention=false attention=true badge=true activity=true';

    // Unchanged results: the response in one go, as every catch-up was
    // before, and a slice per event give the same state and publish as often.
    test('ends as one applied in one go', () async {
      final whole = await run();
      expect(whole.planPauses, 0);
      expect(
        whole.state,
        [
          // The deleted post is gone, and a reply in someone else's thread
          // does not count. The reply in the reader's own thread does, and
          // sets the latest time.
          'chat-1 bold=true dot=true last=39 observed=${now - 39} window=true latest=none',
          '  plain root=null $ordinary',
          '  mention root=null $mentioned',
          '  doomed root=null $mentioned',
          '  $theirRoot root=null $ordinary',
          '  reply to own root=$ownRoot $threadReply',
          // Counted once the lookup found its root to be the reader's.
          '  reply to mine root=$mine $threadReply',
          'chat-2 bold=true dot=false last=50 observed=${now - 50} window=true latest=none',
          '  other plain root=null $ordinary',
          // The signed post is the chat's latest activity: the newer one is
          // named by a deletion, though the deletion is in another chat.
          'chat-4 bold=true dot=true last=38 observed=${now - 38} window=true latest=38',
          '  dm root=null $mentioned',
          '  ${signed.id} root=null $mentioned',
          'unlisted={}',
          'activity=[mention, doomed, reply to own, reply to mine, dm, '
              '${signed.id}]',
          // Every thread a reply belongs to is noted with its chat.
          'threads=[a:1, b:2, c:1, e:1, f:1]',
          'buzz-thread-authored.v1:me=["$ownRoot","$mine"]',
          'buzz-thread-participation.v1:me=["$joinedThread"]',
          // Only the roots outside the window are looked up.
          'lookups=1 [$mine, $theirs]',
        ].join('\n'),
      );
      final sliced = await run(slice: 1);
      expect(sliced.planPauses, greaterThan(events.length * 4));
      expect(sliced.state, whole.state);
      expect(sliced.published, whole.published);
    });

    // The outcome without what an applied response leaves behind whoever
    // reads next: the reader's saved threads and the threads it noted.
    String unsaved(String state) => state
        .split('\n')
        .where(
          (line) =>
              !line.startsWith('buzz-thread-') && !line.startsWith('threads='),
        )
        .join('\n');
    // The outcome whatever order its records were stored in. A live post is
    // stored where it lands, before or after the response's, and neither
    // the unread state nor Home reads anything from the order.
    String unordered(String state) {
      final lines = state.split('\n');
      final sorted = <String>[];
      var records = <String>[];
      for (final line in lines) {
        if (line.startsWith('  ')) {
          records.add(line);
          continue;
        }
        sorted.addAll(records..sort());
        records = [];
        final list = RegExp(r'^(activity|buzz-thread-[^=]*)=\[(.*)\]$');
        sorted.add(switch (list.firstMatch(line)) {
          final match? =>
            '${match[1]}=${match[2]!.split(RegExp(', ?|(?<="),(?=")'))..sort()}',
          null => line,
        });
      }
      return [...sorted, ...records..sort()].join('\n');
    }

    final interleavings =
        <
          String,
          ({
            FutureOr<void> Function(_CatchUpWorld) act,
            // Whether the outcome holds wherever it lands, even after the
            // response was applied.
            bool anywhere,
            // What it adds to the undisturbed outcome, so the row is known
            // to have changed something: a line, several, or true for any
            // change.
            Object changes,
            // Whether the outcome to match is that of it landing just after
            // the response was applied in one go, not while the request is
            // still out.
            bool afterApplied,
            // Whether it retires the catch-up with nobody left to read the
            // response again, so that between two slices it leaves the
            // reader's own threads saved where landing earlier leaves none.
            bool leavesOwnThreads,
          })
        >{
          'a live post the response also holds': (
            act: (w) => w.relay.emit(events[1]),
            anywhere: false,
            changes: true,
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a live post newer than the response': (
            act: (w) => w.relay.emit(post('live', stream, 5, tags: mention)),
            anywhere: false,
            changes: '  live root=null mention=true',
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a live deletion of a post in the response': (
            act: (w) => w.relay.emit(deletion('doomed', 4)),
            anywhere: false,
            changes: true,
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          "a live deletion, in another chat, of a chat's newest post": (
            act: (w) => w.relay.emit(deletion(signed.id, 4)),
            anywhere: false,
            // No older post was verified, so the chat has no latest activity.
            changes: 'window=true latest=none\n  dm root=null',
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          // The reply makes the thread the reader's at once, so the one
          // after it counts where it lands and is not judged again.
          "the reader's own live reply in a thread of the response": (
            act: (w) => w.relay
              ..emit(post('d' * 64, stream, 4, pubkey: 'me', replyTo: theirs))
              ..emit(post('live to theirs', stream, 3, replyTo: theirs)),
            anywhere: false,
            changes:
                '  live to theirs root=$theirs $threadReply\n'
                '  plain root=null $ordinary\n'
                '  mention root=null $mentioned\n'
                '  reply to theirs root=$theirs $threadReply',
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          // Both threads are the reader's from the turn the response lands,
          // so a reply that lands between two slices is judged as one that
          // lands after the response is applied: one also sent to the
          // channel is a mention, and a reaction in the thread is not a
          // reply.
          "live replies in threads the response makes the reader's": (
            act: (w) => w.relay
              ..emit(post('live to own', stream, 4, replyTo: ownRoot))
              ..emit(
                post(
                  'live to all',
                  stream,
                  3,
                  replyTo: ownRoot,
                  tags: const [
                    ['broadcast', '1'],
                  ],
                ),
              )
              // The newest, so the chat's latest time is this reply's.
              ..emit(post('live to joined', stream, 2, replyTo: joinedThread))
              ..emit(
                post(
                  'live reaction',
                  stream,
                  1,
                  replyTo: ownRoot,
                  kind: EventKind.reaction,
                ),
              ),
            anywhere: true,
            // The replies count as thread replies and the one also sent to
            // the channel as a mention, each with its Home activity, ahead
            // of the reply whose older root is looked up.
            changes: [
              'chat-1 bold=true dot=true last=2 observed=',
              '  reply to own root=$ownRoot $threadReply\n'
                  '  live to own root=$ownRoot $threadReply\n'
                  '  live to all root=null $mentioned\n'
                  '  live to joined root=$joinedThread $threadReply\n'
                  '  reply to mine root=$mine $threadReply',
            ],
            afterApplied: true,
            leavesOwnThreads: false,
          ),
          // The response makes the thread the reader's, and so does a reply
          // from the reader's other device that lands after the first live
          // replies. The thread is the reader's from the turn the response
          // lands, so the replies count where they land and the reader's
          // own changes nothing.
          "the reader's own live reply after live replies in a thread the "
              "response makes the reader's": (
            act: (w) => w.relay
              ..emit(post('live to joined', stream, 4, replyTo: joinedThread))
              ..emit(
                post(
                  'live to all joined',
                  stream,
                  3,
                  replyTo: joinedThread,
                  tags: const [
                    ['broadcast', '1'],
                  ],
                ),
              )
              ..emit(
                post(
                  'own live reply',
                  stream,
                  2,
                  pubkey: 'me',
                  replyTo: joinedThread,
                ),
              ),
            anywhere: true,
            changes: [
              'chat-1 bold=true dot=true last=3 observed=',
              '  reply to own root=$ownRoot $threadReply\n'
                  '  live to joined root=$joinedThread $threadReply\n'
                  '  live to all joined root=null $mentioned\n'
                  '  reply to mine root=$mine $threadReply',
            ],
            afterApplied: true,
            leavesOwnThreads: false,
          ),
          // Its thread is the reader's from the turn the response lands, so
          // it is a mention where it lands. The refresh retires the catch-up
          // and the one it starts reads the reply too, which changes nothing.
          'a live reply also sent to the channel, in a thread the response '
              "makes the reader's, then a refresh": (
            act: (w) {
              final live = post(
                'live to all',
                stream,
                3,
                replyTo: ownRoot,
                tags: const [
                  ['broadcast', '1'],
                ],
              );
              w.relay
                ..recentMessages = [...events, live]
                ..emit(live);
              unawaited(w.container.read(channelsProvider.notifier).refresh());
            },
            anywhere: true,
            // A mention, with its Home activity.
            changes: [
              '  reply to own root=$ownRoot $threadReply\n'
                  '  live to all root=null $mentioned\n',
              'activity=[mention, doomed, reply to own, live to all, ',
            ],
            afterApplied: true,
            leavesOwnThreads: false,
          ),
          'a thread followed': (
            act: (w) => w.follows.choose(followed: {theirs}),
            anywhere: false,
            changes: '  other reply to theirs root=$theirs',
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a thread unfollowed': (
            act: (w) => w.follows.choose(unfollowed: {mine, ownRoot}),
            anywhere: false,
            changes: true,
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a chat read': (
            act: (w) => w.reads.read({stream: now - 47}),
            anywhere: false,
            changes: true,
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a chat muted': (
            act: (w) => w.mutes.mute(other),
            anywhere: false,
            changes: true,
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a refresh that finds a newly joined channel': (
            act: (w) {
              w.relay
                ..memberships = [
                  ...w.relay.memberships,
                  _membership(joined, 'me'),
                ]
                ..metadata = [
                  ...w.relay.metadata,
                  _meta(id: joined, name: 'chat-j', channelType: 'stream'),
                ]
                ..recentMessages = [
                  ...events,
                  post('joined plain', joined, 30),
                  post('later', stream, 3, tags: mention),
                ];
              unawaited(w.container.read(channelsProvider.notifier).refresh());
            },
            anywhere: false,
            changes: '  joined plain root=null',
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a refresh after leaving a channel': (
            act: (w) {
              w.relay.memberships = [
                for (final membership in w.relay.memberships)
                  if (!membership.tags.any((tag) => tag.contains(other)))
                    membership,
              ];
              unawaited(w.container.read(channelsProvider.notifier).refresh());
            },
            anywhere: false,
            changes: true,
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a reconnect': (
            act: (w) {
              // The first response's deletion goes with that response.
              w.relay.recentMessages = [
                for (final event in events)
                  if (event.kind != EventKind.deletion) event,
                post('missed', stream, 2, tags: mention),
              ];
              w.relay
                ..setStatus(SessionStatus.reconnecting)
                ..setStatus(SessionStatus.connected);
            },
            anywhere: false,
            changes: '  gone root=null mention=true',
            afterApplied: false,
            leavesOwnThreads: false,
          ),
          'a switch to another identity': (
            act: (w) {
              w.relay.memberships = [_membership(other, _otherPk)];
              w.relay.recentMessages = [post('theirs to read', other, 9)];
              w.container.read(_testPubkeyProvider.notifier).set(_otherPk);
            },
            anywhere: true,
            changes: '  theirs to read root=null',
            afterApplied: false,
            leavesOwnThreads: true,
          ),
          'signing out': (
            act: (w) =>
                w.container.read(_testPubkeyProvider.notifier).set(null),
            anywhere: false,
            changes: true,
            afterApplied: false,
            leavesOwnThreads: true,
          ),
          'the channel list going away': (
            act: (w) => w.dispose(),
            anywhere: true,
            changes: 'gone',
            afterApplied: false,
            leavesOwnThreads: false,
          ),
        };
    // One test a row, so each has the whole time limit to itself.
    for (final MapEntry(key: name, value: row) in interleavings.entries) {
      test(
        'ends the same wherever this lands between two slices: $name',
        () async {
          final whole = await run();
          final sliced = await run(slice: 1);
          // What it leaves when it lands while the request is still out: the
          // response is then applied in one go to the state it left. Or, for
          // a row that says so, when it lands just after that.
          final before = await run(
            act: row.act,
            afterApplied: row.afterApplied,
          );
          expect(before.state, switch (row.changes) {
            final String line => contains(line),
            final List<String> lines => allOf([
              for (final line in lines) contains(line),
            ]),
            _ => isNot(whole.state),
          }, reason: name);
          final pauses = row.anywhere
              ? sliced.planPauses + 2
              : sliced.planPauses;
          for (var at = 1; at <= pauses; at++) {
            final between = await run(slice: 1, at: at, act: row.act);
            // Past the plan's own pauses the response is applied, and what it
            // saved and noted of the reader's threads stays.
            final view =
                row.leavesOwnThreads ||
                    at > sliced.planPauses && !row.afterApplied
                ? unsaved
                : (String state) => state;
            // Which roots were looked up, not how often: an applied response
            // has started its lookup before a refresh that lands after it.
            String lookedUp(String state) => row.afterApplied
                ? state.replaceFirst(RegExp(r'lookups=\d+ '), 'lookups=')
                : state;
            expect(
              unordered(lookedUp(view(between.state))),
              unordered(lookedUp(view(before.state))),
              reason: '$name at pause $at',
            );
            if (row.leavesOwnThreads && at <= sliced.planPauses) {
              expect(
                between.state,
                allOf(
                  contains('buzz-thread-authored.v1:me=["$ownRoot"]'),
                  contains('buzz-thread-participation.v1:me=["$joinedThread"]'),
                ),
                reason: '$name at pause $at',
              );
              expect(before.state, isNot(contains(':me=')), reason: name);
            }
          }
        },
      );
    }

    // A full window of quiet agent posts can hide an older unread post, so
    // its oldest quiet post is counted and the chat stays unread. Here that
    // post is a reply in the reader's own thread. Its live copy is refused
    // wherever it lands, and must not cost the chat the copy the response
    // holds.
    test('keeps the quiet post that stands for a full window when its live '
        'copy lands between two slices', () async {
      final marker = post(
        'quiet reply',
        stream,
        2999,
        replyTo: ownRoot,
        tags: quiet,
      );
      events = [
        post(ownRoot, stream, 3000, pubkey: 'me'),
        marker,
        for (var i = 0; i < 998; i++)
          post('quiet $i', stream, 2998 - i, tags: quiet),
      ];
      void live(_CatchUpWorld w) => w.relay.emit(marker);

      final whole = await run();
      expect(
        whole.state,
        allOf(
          startsWith('chat-1 bold=true dot=false '),
          contains('\n  quiet reply root=null $ordinary\n'),
          isNot(contains('  quiet 0 ')),
        ),
      );
      expect((await run(act: live)).state, whole.state);
      expect((await run(act: live, afterApplied: true)).state, whole.state);
      final sliced = await run(slice: 600);
      expect(sliced.planPauses, greaterThan(5));
      expect(sliced.state, whole.state);
      for (var at = 1; at <= sliced.planPauses; at++) {
        final between = await run(slice: 600, at: at, act: live);
        expect(between.state, whole.state, reason: 'at pause $at');
      }
    });

    // The reader's only reply in someone else's thread is in the response,
    // and a later reply in that thread is not. The chat's read mark moves
    // past the reader's reply and a refresh retires the catch-up, so the one
    // that replaces it never sees the reader's reply. The later reply still
    // counts, as it does when the same lands just after the response is
    // applied: the thread was saved in the turn the response landed. Unless
    // the response deletes the reader's reply, as its author or a moderator
    // can.
    final ownReplyDeletions = {
      '': null,
      ', but not of a post the response deletes': EventKind.deletion,
      ', but not of a post a moderator deletes in the response':
          EventKind.nip29DeleteEvent,
    };
    for (final MapEntry(key: name, value: kind) in ownReplyDeletions.entries) {
      final deleted = kind != null;
      test('keeps the threads of the reader\'s own posts when a refresh '
          'retires it between two slices$name', () async {
        if (kind != null) {
          events = [...events, deletion('own reply', 35, kind: kind)];
        }
        final later = post('later reply', stream, 3, replyTo: joinedThread);
        void act(_CatchUpWorld w) {
          w.relay.recentMessages = [...events, later];
          w.reads.read({stream: now - 39});
          unawaited(w.container.read(channelsProvider.notifier).refresh());
        }

        // What the reader has of the later reply: whether it counts, with
        // its Home activity, and the saved thread.
        String view(String state) {
          final lines = state.split('\n');
          return [
            ...lines.where((line) => line.startsWith('  later reply ')),
            'activity=${lines.any((line) => line.startsWith('activity=') && line.contains('later reply'))}',
            ...lines.where(
              (line) => line.startsWith('buzz-thread-participation'),
            ),
          ].join('\n');
        }

        final after = await run(act: act, afterApplied: true);
        expect(
          view(after.state),
          deleted
              ? 'activity=false\nbuzz-thread-participation.v1:me=[]'
              : '  later reply root=$joinedThread $threadReply\n'
                    'activity=true\n'
                    'buzz-thread-participation.v1:me=["$joinedThread"]',
        );
        final sliced = await run(slice: 1);
        for (var at = 1; at <= sliced.planPauses + 2; at++) {
          final between = await run(slice: 1, at: at, act: act);
          expect(
            view(between.state),
            view(after.state),
            reason: 'at pause $at',
          );
        }
      });
    }

    // A reply also sent to the channel, in a thread that is not the
    // reader's, is ordinary unread. A catch-up that reads it again once the
    // thread is followed leaves the record it holds, so there is nothing for
    // an unfollow to undo.
    test('leaves a held reply also sent to the channel as it is when its '
        'thread is followed, then unfollowed', () async {
      events = [
        post('plain', stream, 60),
        post('to all', stream, 50, replyTo: theirs, tags: toChannel),
      ];
      Future<void> followed(_CatchUpWorld w, {required bool then}) async {
        bool isUnread(List<NostrFilter> batch) =>
            batch.isNotEmpty && batch.every((filter) => filter.since != null);
        int catchUps() => w.relay.queryBatches.where(isUnread).length;
        var before = catchUps();
        w.follows.choose(followed: {theirs}, channelByRoot: {theirs: stream});
        await _waitUntil(() => catchUps() > before);
        await _settle();
        if (!then) return;
        before = catchUps();
        w.follows.choose(unfollowed: {theirs}, channelByRoot: {theirs: stream});
        await _settle();
        await w.container.read(channelsProvider.notifier).refresh();
        await _waitUntil(() => catchUps() > before);
        await _settle();
      }

      String held(String state) => state
          .split('\n')
          .where(
            (line) => line.startsWith('chat-1') || line.startsWith('  to all'),
          )
          .join('\n')
          .replaceFirst(RegExp(r' last=.*'), '');
      const asOrdinary =
          'chat-1 bold=true dot=false\n'
          '  to all root=null $ordinary';
      expect(held((await run()).state), asOrdinary);
      final follow = await run(
        act: (w) => followed(w, then: false),
        afterApplied: true,
      );
      expect(held(follow.state), asOrdinary);
      final unfollow = await run(
        act: (w) => followed(w, then: true),
        afterApplied: true,
      );
      expect(held(unfollow.state), asOrdinary);
    });

    // A deletion that names no post of the response changes nothing the
    // plan read, so the plan carries on where it was: the removal of a
    // reaction, a deletion in a chat and a moderator's, of posts read long
    // ago. The outcome is that of the same landing while the request is out.
    test('is not worked out again for a live deletion of a post it does not '
        'hold', () async {
      final sliced = await run(slice: 1);
      final ghosts = {
        'a reaction removed': deletion('ghost', 2, channel: null),
        'a post deleted': deletion('ghost', 2),
        'a post removed by a moderator': deletion(
          'ghost',
          2,
          kind: EventKind.nip29DeleteEvent,
        ),
      };
      for (final MapEntry(key: name, value: ghost) in ghosts.entries) {
        void act(_CatchUpWorld w) => w.relay.emit(ghost);
        final before = await run(act: act);
        for (var at = 1; at <= sliced.planPauses; at++) {
          final between = await run(slice: 1, at: at, act: act);
          expect(
            between.planPauses,
            sliced.planPauses,
            reason: '$name at pause $at',
          );
          expect(between.state, before.state, reason: '$name at pause $at');
        }
      }
    });

    // The deletions seen so far are kept up to a limit, oldest out first.
    // Here the ones that name no chat are at it, and the oldest names a post
    // of the response. One more pushes that one out, wherever it lands, so
    // the post counts again: the plan that judged it deleted is worked out
    // again. The same holds when the chat's own are two short of the limit:
    // one more leaves room for only one of the two the response applies.
    for (final (name, channel, held) in [
      ('', null, 1000),
      (", with the response's own deletions", stream, 998),
    ]) {
      test('is worked out again when a live deletion pushes out an older one '
          'of a post it holds$name', () async {
        void full(_CatchUpWorld w) => w.relay.emit(
          deletion(
            'plain',
            9,
            channel: channel,
            id: 'full',
            also: [for (var i = 1; i < held; i++) 'ghost $i'],
          ),
        );
        void act(_CatchUpWorld w) =>
            w.relay.emit(deletion('one more', 2, channel: channel));

        final kept = await run(first: full);
        expect(kept.state, isNot(contains('  plain root=null')));
        final before = await run(first: full, act: act);
        expect(before.state, contains('  plain root=null $ordinary'));
        final sliced = await run(slice: 1, first: full);
        expect(sliced.state, kept.state);
        for (var at = 1; at <= sliced.planPauses; at++) {
          final between = await run(slice: 1, at: at, first: full, act: act);
          expect(between.state, before.state, reason: 'at pause $at');
        }
      });
    }

    // A catch-up whose inputs change at every pause still finishes: after a
    // few attempts it is worked out in one go. Each deletion names a post
    // of the response that the response itself deletes, so each starts the
    // plan again and none changes the outcome.
    test('still finishes when its inputs change at every pause', () async {
      final whole = await run();
      final sliced = await run(slice: 1);
      var again = 0;
      final restless = await run(
        slice: 1,
        everyPause: true,
        act: (w) => w.relay.emit(deletion('gone', 1, id: 'again ${again++}')),
      );
      expect(again, greaterThan(1));
      expect(restless.planPauses, lessThan(sliced.planPauses));
      expect(restless.state, whole.state);
    });
  });
}
