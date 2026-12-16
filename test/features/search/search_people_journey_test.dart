import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/profile/profile_provider.dart';
import 'package:buzz/features/search/people_bands.dart';
import 'package:buzz/features/search/people_rank.dart';
import 'package:buzz/features/search/search_page.dart';
import 'package:buzz/features/search/search_provider.dart';
import 'package:buzz/shared/identity_archives/identity_archives.dart';
import 'package:buzz/shared/me/me_sync.dart';
import 'package:buzz/shared/profile/profile_event_parser.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';
import 'package:buzz/shared/widgets/bottom_up_page_route.dart';
import 'package:buzz/shared/widgets/buzz_loading_indicator.dart';
import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/recipient_directory_session.dart';
import '../../helpers/widget_helpers.dart';

// Main Search lists the people the relay returns for the query together with
// the people this device already knows, so a coworker the relay's page misses
// is still found, the people the viewer already talks to lead, and the people
// who still match stay listed while the next query loads. A row is ranked by
// the name its title shows, which is the cached name where the relay sends
// another. A query of several words finds a name by its words in any order.
// The people text is the typed text without a leading "@"; a "#" asks for no
// people, and a
// pasted public key reads that one person, through the profile cache, so
// the row's name lookup does not read them a second time, and lists a person
// the cache already holds, or the community has verified, without waiting
// for a read, and one the community verifies while their key's read is
// retried. A key's read waits out a rate limit, and for a socket that is
// down, as the session holds it, but is not sent again during either. A read
// the relay
// or the connection drops is sent again quietly, up to three times, while
// People is on screen: listed by the filter, with Search open, uncovered and
// the app in use. A read still in flight when its answer stops being wanted
// is aborted, and not sent again. A tap on a person opens their DM, and says
// so when it cannot. Search opens over a home page as its own route, in the
// pane a conversation opens in, as it does in the app. The page, the pane,
// the search notifier, the channel actions, the channel list and the profile
// cache are real; only the relay session, the jitter of the retry waits and
// stored state are faked, profiles are parsed in place, and the 10 seconds of
// the retries are counted in the test's fake time.

// The viewer's channels: a DM with Sam Rivera, a channel they share with
// one of the relay's Sams, and one named as Desmond's name starts.
const _dmId = 'dm-sam';
const _teamId = 'team';
const _designId = 'design';

// Cached on this device, and never on the relay's page.
final _sam = 'a1' * 32;
final _sriv = 'a2' * 32;
final _verifiedSam = 'a3' * 32;
final _agent = 'a4' * 32;
// Cached too, with the profile name "Sriv". Their community verified them as
// Alex Jones, and that is the name their row shows.
final _alex = 'a5' * 32;

// Cached as Noor Vale. On the relay their profile is now named Rivera.
final _noor = 'a6' * 32;
// Known only by the name their community verified, Tove Lund: this device
// holds no profile of theirs, and nor does the relay.
final _tove = 'a7' * 32;

// More archived matches than search keeps, each a better match for "rivera"
// than Sam Rivera.
final _archived = [
  for (var i = 0; i < 24; i++) (0x10 + i).toRadixString(16) * 32,
];

// Found only by the relay.
final _ace = 'c1' * 32;
final _zed = 'c2' * 32;
// No name the viewer types finds Pat: only their public key does.
final _pat = 'c3' * 32;
final _desmond = 'c4' * 32;
// Found only by their public key too, and only on the read's second try.
final _kit = 'c6' * 32;
// Known to nobody: the relay refuses to read Remy's profile.
final _remy = 'c7' * 32;
// Named, by their own profile, as Remy's public key.
final _namedAsRemy = 'c5' * 32;
// Known to nobody when their keys are typed. The community's verified names
// for them, Edda Holm and Finn Aske, arrive while the searches are retried.
final _edda = 'ca' * 32;
final _finn = 'cb' * 32;
// Found only by their public keys, and searched for while the relay is rate
// limiting this client.
final _lou = 'c8' * 32;
final _mio = 'c9' * 32;
// Found only by their public key, and searched for while the session's
// socket is down.
final _ora = 'cc' * 32;

String _npub(String pubkey) =>
    nostr.Nip19.encode(prefix: nostr.Nip19Prefix.npub, data: pubkey);

// The relay's full page for "sam", in the order it ranked them. One is named
// exactly "Sam", one is Sam Reyes, and one shares a channel with the viewer.
final _sams = [for (var i = 0; i < 24; i++) (0x40 + i).toRadixString(16) * 32];
const _exactSam = 12;
const _reyes = 15;
const _teammate = 20;
const _newTeammate = 7;

NostrEvent _profile(String pubkey, Map<String, String> content) => NostrEvent(
  id: '$pubkey-profile',
  pubkey: pubkey,
  createdAt: 1700000000,
  kind: 0,
  tags: const [],
  content: jsonEncode(content),
  sig: 'sig',
);

/// The jitter of the retry waits: always draws [unit], which is in [0, 1), so
/// each wait is its ceiling times 0.5 + [unit] / 2, to the millisecond.
class _Jitter implements Random {
  double unit = 0;

  @override
  double nextDouble() => unit;

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  int nextInt(int max) => throw UnimplementedError();
}

Finder _row(String pubkey) => find.byKey(ValueKey('search-person-row-$pubkey'));

Finder _inRow(String pubkey, String text) =>
    find.descendant(of: _row(pubkey), matching: find.text(text));

void main() {
  testWidgets('people search finds cached coworkers the relay page misses', (
    tester,
  ) async {
    // Tall enough that every row is built.
    tester.view.physicalSize = const Size(800, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final viewer = nostr.Keys.generate();
    final session = _PeopleSession(viewer.public);
    final jitter = _Jitter();
    debugPeopleBandsBuilt = 0;
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          relayConfigProvider.overrideWith(() => _Community(viewer.nsec)),
          relaySessionProvider.overrideWith(() => session),
          profileProvider.overrideWith(() => _Viewer(viewer.public)),
          identityArchivesProvider.overrideWith((ref) async => {..._archived}),
          verifiedProfilesProvider.overrideWith(
            () => _VerifiedNames({
              _verifiedSam: const VerifiedProfile(
                displayName: 'Sam',
                username: 'srao',
                fullName: 'Sam Rao',
                issuerLabel: 'Example Org',
                verifiedAt: 1,
                checked: true,
                multipleIssuers: false,
              ),
              _alex: const VerifiedProfile(
                displayName: 'Alex Jones',
                username: 'ajones',
                issuerLabel: 'Example Org',
                verifiedAt: 1,
                checked: true,
                multipleIssuers: false,
              ),
              _tove: const VerifiedProfile(
                displayName: 'Tove Lund',
                username: 'tlund',
                issuerLabel: 'Example Org',
                verifiedAt: 1,
                checked: true,
                multipleIssuers: false,
              ),
            }),
          ),
          savedPrefsProvider.overrideWithValue(prefs),
          meGroupsProvider.overrideWith((ref) => const Stream.empty()),
          peopleRetryJitterProvider.overrideWithValue(jitter),
          // The 10 seconds of the retries are counted in the test's fake
          // time, which the app's own stopwatch does not follow.
          peopleRetryStopwatchProvider.overrideWithValue(
            () => clock.stopwatch(),
          ),
          // Profile parsing is real, but off the isolate fake time can't run.
          profileEventBatchParserProvider.overrideWithValue(
            (events) async => events.map(parseProfileEvent).toList(),
          ),
        ],
        child: const _Home(),
      ),
    );
    Future<void> openSearch() async {
      await tester.tap(find.text('Open search'));
      await tester.pumpAndSettle();
    }

    await openSearch();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SearchPage)),
    );
    final cache = container.read(userCacheProvider.notifier);
    for (final key in _archived) {
      cache.put(UserProfile(pubkey: key, displayName: 'Rivera $key'));
    }
    cache
      ..put(
        UserProfile(
          pubkey: _sam,
          displayName: 'Sam Rivera',
          nip05Handle: 'sam@example.org',
        ),
      )
      ..put(UserProfile(pubkey: _sriv, displayName: 'Sriv Patel'))
      ..put(UserProfile(pubkey: _verifiedSam, displayName: 'Sam'))
      ..put(UserProfile(pubkey: _alex, displayName: 'Sriv'))
      ..put(UserProfile(pubkey: viewer.public, displayName: 'Rivera Viewer'))
      ..put(
        UserProfile(
          pubkey: _agent,
          displayName: 'Rivera Bot',
          ownerPubkey: viewer.public,
        ),
      );

    final spinner = find.byType(BuzzLoadingIndicator);
    // The keystroke's frame: nothing has been asked of the relay yet.
    Future<void> type(String query) async {
      await tester.enterText(
        find.descendant(
          of: find.byType(SearchPage),
          matching: find.byType(TextField),
        ),
        query,
      );
      await tester.pump();
    }

    // The debounce, then the relay's answer.
    Future<void> settle() async {
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(spinner, findsNothing);
    }

    Future<void> search(String query) async {
      await type(query);
      await settle();
    }

    void expectListed(
      Iterable<String> listed, {
      Iterable<String> gone = const [],
    }) {
      for (final key in listed) {
        expect(_row(key), findsOneWidget);
      }
      for (final key in gone) {
        expect(_row(key), findsNothing);
      }
    }

    // The relay finds nobody for "rivera", but Sam Rivera is cached.
    await search('rivera');
    expect(session.searches, ['rivera']);
    expect(_row(_sam), findsOneWidget);
    expect(find.text("No results for 'rivera'"), findsNothing);
    // A cached row reads like a relay row: the name, then the NIP-05 handle.
    expect(_inRow(_sam, 'Sam Rivera'), findsOneWidget);
    expect(_inRow(_sam, 'sam@example.org'), findsOneWidget);
    // The viewer, a cached agent and archived people are not listed, and the
    // archived ones do not take Sam's place among the rows search keeps.
    expect(_row(viewer.public), findsNothing);
    expect(_row(_agent), findsNothing);
    for (final key in _archived) {
      expect(_row(key), findsNothing);
    }

    // The relay finds Ace by a profile name the row does not show, and Zed by
    // something that is no name at all. Both stay, after the cached person
    // whose shown name matches; Zed, whom the relay ranked first, goes last.
    // The relay ranked Alex Jones above them all, since their profile name is
    // exactly "Sriv". Their row reads Alex Jones, so that name is not shown
    // either: they follow the cached person too, and do not lead as someone
    // whose row reads "Sriv" would.
    session.answers['sriv'] = [
      _profile(_alex, {'display_name': 'Sriv'}),
      _profile(_zed, {'display_name': 'Zed', 'nip05': 'sriv@example.org'}),
      _profile(_ace, {'display_name': 'Ace', 'name': 'sriv'}),
    ];
    await search('sriv');
    double top(String pubkey) => tester.getTopLeft(_row(pubkey)).dy;
    expect(_inRow(_alex, 'Alex Jones'), findsOneWidget);
    expect(top(_sriv), lessThan(top(_alex)));
    expect(top(_alex), lessThan(top(_ace)));
    expect(top(_ace), lessThan(top(_zed)));
    // Without a NIP-05 handle the cached row shows the short key.
    expect(_inRow(_sriv, shortPubkey(_sriv)), findsOneWidget);
    // The relay does not return Alex Jones for "sri". This device finds its
    // cached people by the names their rows show, so the replaced profile
    // name does not list them, and their verified name does. The avatar's
    // initial is then the shown name's.
    await search('sri');
    expectListed([_sriv], gone: [_alex]);
    await search('jones');
    expect(_inRow(_alex, 'Alex Jones'), findsOneWidget);
    expect(_inRow(_alex, 'A'), findsOneWidget);
    expect(_inRow(_alex, 'S'), findsNothing);

    // A surname that is only in a verified name still finds its person.
    await search('sam r');
    expect(_row(_sam), findsOneWidget);
    expect(_row(_verifiedSam), findsOneWidget);
    expect(_row(_sriv), findsNothing);

    // The relay returns a full page of Sams, and Sam Rivera is not on it.
    // People the viewer already relates to lead: after the two people named
    // exactly "Sam", the Sam they DM, then the Sam they share a channel
    // with, whom the relay ranked twenty-first, then strangers as the relay
    // ranked them.
    session.answers['sam'] = [
      for (final (i, key) in _sams.indexed)
        _profile(key, {
          'display_name': switch (i) {
            _exactSam => 'Sam',
            _reyes => 'Sam Reyes',
            _ => 'Sam Person $i',
          },
        }),
    ];
    await search('sam');
    final shown = [
      _sams[_exactSam],
      _verifiedSam,
      _sam,
      _sams[_teammate],
      ..._sams.take(4),
    ];
    for (final key in shown) {
      expect(_row(key), findsOneWidget);
    }
    expect([for (final key in shown) top(key)], isSorted<num>());
    expect(_row(_sams[4]), findsNothing);
    // The relationships were read once, for the first search, and reused by
    // every search since. The channel list was published again meanwhile
    // (each search loads the open-channel directory), but with the same
    // channels and rosters.
    expect(debugPeopleBandsBuilt, 1);

    // Typing on keeps the people the new text still matches, in place of an
    // empty list, before the relay is asked again: Sam Rivera, the relay's
    // Sam Reyes, who was below the fold, and the Sam whose verified surname
    // is Rao. Everyone else goes at once, the exact "Sam" included: only the
    // current query's answer keeps a row no name matches.
    final held = session.holds['sam r'] = Completer<void>();
    final kept = [_sam, _sams[_reyes], _verifiedSam];
    final dropped = [_sams[_exactSam], _sams[_teammate], ..._sams.take(4)];
    await type('sam r');
    expect(session.searches.last, 'sam');
    expectListed(kept, gone: dropped);
    expect([for (final key in kept) top(key)], isSorted<num>());
    expect(spinner, findsOneWidget);
    // The read for the new text is in flight, and they are still listed.
    await tester.pump(const Duration(milliseconds: 300));
    expect(session.searches.last, 'sam r');
    expectListed(kept, gone: dropped);
    expect(spinner, findsOneWidget);
    // The relay refuses that read. The rows stay where they were, Sam Reyes
    // too, whom only the relay's last page knows, and the spinner settles: a
    // refusal is not asked again.
    session.failures['sam r'] = 403;
    held.complete();
    await tester.pumpAndSettle();
    expect(spinner, findsNothing);
    expectListed(kept, gone: dropped);
    expect([for (final key in kept) top(key)], isSorted<num>());
    expect(find.text("No results for 'sam r'"), findsNothing);

    // Clearing the field forgets the last page: text it matches lists nobody
    // until the relay answers.
    await type('');
    await type('sam');
    expectListed(const [], gone: [..._sams, _sam, _verifiedSam]);

    // One of those strangers joins the shared channel, and the channel list
    // reloads, as it does on resume. The next search lists both channel
    // co-members first, as the relay ranked them, and reads the
    // relationships again, since a roster changed. The keystroke does not:
    // it ranks by the relationships already read.
    session.join(_teamId, _sams[_newTeammate]);
    await container.read(channelsProvider.notifier).refresh();
    session.answers['sam p'] = session.answers['sam']!;
    await type('sam p');
    expect(debugPeopleBandsBuilt, 1);
    await settle();
    final related = [_sams[_newTeammate], _sams[_teammate], ..._sams.take(6)];
    for (final key in related) {
      expect(_row(key), findsOneWidget);
    }
    expect([for (final key in related) top(key)], isSorted<num>());
    expect(debugPeopleBandsBuilt, 2);

    // The relay's answer replaces the kept rows. The Sam Persons stay while
    // "sam pe" loads, and go when the relay finds nobody for it.
    await type('sam pe');
    expectListed(related);
    await settle();
    expectListed(const [], gone: _sams);
    expect(find.text("No results for 'sam pe'"), findsOneWidget);

    // The relay is down for a read and for each quiet retry of it. The
    // cached match shows from the first failure, and the spinner stays until
    // the last retry ends: no error, and no endless spinner. With the jitter
    // at its lowest the waits are half their ceilings, so the retries go
    // 0.5, 1.5 and 3.5 seconds after the read first failed.
    session.failures['river'] = 503;
    await type('river');
    await tester.pump(const Duration(milliseconds: 300));
    expect(_row(_sam), findsOneWidget);
    expect(spinner, findsOneWidget);
    for (final (reads, wait) in const [(1, 500), (2, 1000), (3, 2000)]) {
      await tester.pump(Duration(milliseconds: wait - 1));
      expect(
        session.searches.where((text) => text == 'river'),
        hasLength(reads),
      );
      expect(spinner, findsOneWidget);
      await tester.pump(const Duration(milliseconds: 1));
      expect(
        session.searches.where((text) => text == 'river'),
        hasLength(reads + 1),
      );
    }
    // The fourth read is the last: the spinner settles as it fails.
    await tester.pump();
    expect(spinner, findsNothing);
    await tester.pump(const Duration(seconds: 10));
    expect(_row(_sam), findsOneWidget);
    expect(find.text("No results for 'river'"), findsNothing);
    // One relay read per settled query, and three retries of the one read
    // the relay was down for. The refused read was sent once.
    expect(session.searches, [
      'rivera',
      'sriv',
      'sri',
      'jones',
      'sam r',
      'sam',
      'sam r',
      'sam p',
      'sam pe',
      ...List.filled(4, 'river'),
    ]);

    // Rows are a snapshot per query. Profiles that arrive afterwards publish
    // nothing from search and send nothing.
    var published = 0;
    final listener = container.listen(searchProvider, (_, _) => published++);
    addTearDown(listener.close);
    final requests = session.requests;
    for (final key in ['d1' * 32, 'd2' * 32, 'd3' * 32]) {
      cache.put(UserProfile(pubkey: key, displayName: 'River $key'));
    }
    await tester.pumpAndSettle();
    expect(published, 0);
    expect(session.requests, requests);
    expect(_row('d1' * 32), findsNothing);

    // A row's title is the name this device has cached, where it has one,
    // and the row is ranked by it. The relay finds Noor Vale for "rivera" by
    // the name their profile has there, which the row does not show: it
    // counts as a hidden name. So Sam Rivera, whom the viewer DMs, comes
    // first, where a row that read "Rivera" would lead.
    cache.put(UserProfile(pubkey: _noor, displayName: 'Noor Vale'));
    session.answers['rivera'] = [
      _profile(_noor, {'display_name': 'Rivera'}),
    ];
    await search('rivera');
    expect(_inRow(_noor, 'Noor Vale'), findsOneWidget);
    expect(top(_sam), lessThan(top(_noor)));
    // The title keeps the row as well. It stays for "vale" from the
    // keystroke, and when the relay refuses that read.
    session.failures['vale'] = 403;
    await type('vale');
    expectListed([_noor], gone: [_sam]);
    await settle();
    expectListed([_noor], gone: [_sam]);
    expect(find.text("No results for 'vale'"), findsNothing);

    // The relay drops a read twice, then answers. With the jitter at its
    // middle the retries wait 750 ms, then 1.5 s. Pat is found on the third
    // read, and until then the spinner stays in place of "No results".
    final noResults = find.byKey(const Key('search-no-results-state'));
    jitter.unit = 0.5;
    session.searches.clear();
    session.failures
      ..remove('river')
      ..['quill'] = 503;
    session.answers['quill'] = [
      _profile(_pat, {'display_name': 'Pat Quill'}),
    ];
    await type('quill');
    await tester.pump(const Duration(milliseconds: 300));
    expect(session.searches, ['quill']);
    await tester.pump(const Duration(milliseconds: 749));
    expect(session.searches, ['quill']);
    expect(spinner, findsOneWidget);
    expect(noResults, findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    expect(session.searches, ['quill', 'quill']);
    session.failures.remove('quill');
    // The second wait starts when the first retry fails.
    await tester.pump(const Duration(milliseconds: 1499));
    expect(session.searches, ['quill', 'quill']);
    expect(spinner, findsOneWidget);
    expect(noResults, findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();
    expect(session.searches, ['quill', 'quill', 'quill']);
    expect(_inRow(_pat, 'Pat Quill'), findsOneWidget);
    expect(spinner, findsNothing);

    // A keystroke during the wait drops the retry: the old text is not asked
    // for again, and the new text waits out its own 750 ms. The old text's
    // wait would have ended 450 ms into it.
    session.searches.clear();
    session.failures
      ..['quip'] = 503
      ..['qui'] = 503;
    await type('quip');
    await tester.pump(const Duration(milliseconds: 300));
    await type('qui');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 749));
    expect(session.searches, ['quip', 'qui']);
    session.failures.remove('qui');
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10));
    expect(session.searches, ['quip', 'qui', 'qui']);

    // A wait can end late: its timer does not fire while the UI isolate is
    // busy. No retry is sent later than 10 seconds after the first read, so
    // a 750 ms wait held until exactly then is followed by the read, and one
    // held a millisecond longer by nothing. The spinner settles either way:
    // the read sent again fails with no time left for another wait.
    //
    // Those 10 seconds are counted here in fake time. In the app they are
    // counted by a stopwatch the clock does not move: one made as the app
    // makes it is started and read under a clock that throws when read. What
    // it has counted is not asserted, since that is real time, which a
    // stalled test would stretch.
    expect(
      () => withClock(Clock(() => throw StateError('the clock was read')), () {
        final plain = ProviderContainer();
        addTearDown(plain.dispose);
        final app = plain.read(peopleRetryStopwatchProvider)()..start();
        return app.elapsed;
      }),
      returnsNormally,
    );
    for (final (text, held, reads) in const [
      ('quit', 10000, 2),
      ('quits', 10001, 1),
    ]) {
      session.searches.clear();
      session.failures[text] = 503;
      await type(text);
      await tester.pump(const Duration(milliseconds: 300));
      expect(session.searches, [text], reason: text);
      expect(spinner, findsOneWidget, reason: text);
      (tester.binding as AutomatedTestWidgetsFlutterBinding).elapseBlocking(
        Duration(milliseconds: held),
      );
      await tester.pump(Duration.zero);
      expect(session.searches, List.filled(reads, text), reason: text);
      expect(spinner, findsNothing, reason: text);
      await tester.pump(const Duration(seconds: 10));
      expect(session.searches, List.filled(reads, text), reason: text);
    }

    // Messages lists no people, so a read the relay drops there is not sent
    // again, and the spinner settles after the one read.
    Future<void> filter(String label) async {
      await tester.tap(find.text(label));
      await tester.pump();
    }

    session.searches.clear();
    session.failures
      ..['quiz'] = 503
      ..['quizzes'] = 503;
    await filter('Messages');
    await search('quiz');
    expect(noResults, findsOneWidget);
    // Choosing Messages during a wait drops the retry and the spinner.
    await filter('All');
    await type('quizzes');
    await tester.pump(const Duration(milliseconds: 300));
    expect(spinner, findsOneWidget);
    await filter('Messages');
    await tester.pump();
    expect(spinner, findsNothing);
    await tester.pump(const Duration(seconds: 10));
    expect(session.searches, ['quiz', 'quizzes']);
    await filter('All');

    // A retry is for people on screen. Each of these takes People off it
    // during the first wait: a route pushed over Search, Search closing, and
    // Search removed. The retry is dropped there and then, the spinner
    // settles, and nothing more is read, not even once People is back: the
    // next keystroke reads again.
    final navigator = Navigator.of(tester.element(find.byType(SearchPage)));
    final offScreen =
        <String, (Future<void> Function(), Future<void> Function())>{
          'quad': (
            () {
              unawaited(
                navigator.push(
                  MaterialPageRoute<void>(builder: (_) => const SizedBox()),
                ),
              );
              return tester.pump();
            },
            () async => navigator.pop(),
          ),
          'queue': (
            () async {
              await tester.tap(find.byKey(const Key('search-close')));
              await tester.pump();
            },
            () => tester.tap(find.text('Open search')),
          ),
          // Search goes with no transition, as when what it is over is
          // replaced.
          'quest': (
            () {
              navigator.removeRoute(
                ModalRoute.of(tester.element(find.byType(SearchPage)))!,
              );
              return tester.pump();
            },
            () => tester.tap(find.text('Open search')),
          ),
        };
    for (final MapEntry(key: text, value: (leave, comeBack))
        in offScreen.entries) {
      session.searches.clear();
      session.failures[text] = 503;
      await type(text);
      await tester.pump(const Duration(milliseconds: 300));
      expect(session.searches, [text], reason: text);
      expect(container.read(searchProvider).isLoading, isTrue, reason: text);
      await leave();
      expect(container.read(searchProvider).isLoading, isFalse, reason: text);
      await tester.pump(const Duration(seconds: 10));
      await comeBack();
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 10));
      expect(session.searches, [text], reason: text);
      expect(find.byType(SearchPage), findsOneWidget, reason: text);
    }

    // The app leaving the foreground takes People off screen too, but only
    // once the app is hidden. An inactive app has lost input focus and is
    // still visible, beside the focused app of a split screen or under the
    // notification shade, so its retry is sent: here the first, 750 ms in.
    final lifecycle = tester.binding.handleAppLifecycleStateChanged;
    bool loading() => container.read(searchProvider).isLoading;
    session.searches.clear();
    session.failures['quay'] = 503;
    await type('quay');
    await tester.pump(const Duration(milliseconds: 300));
    expect(session.searches, ['quay']);
    lifecycle(AppLifecycleState.inactive);
    await tester.idle();
    expect(loading(), isTrue);
    await tester.pump(const Duration(milliseconds: 749));
    expect(session.searches, ['quay']);
    await tester.pump(const Duration(milliseconds: 1));
    expect(session.searches, ['quay', 'quay']);
    expect(loading(), isTrue);
    // The app is hidden during the second wait, which that drops. No frame
    // is drawn here: a hidden app draws none, so the page cannot wait for a
    // rebuild to say that People is off screen.
    lifecycle(AppLifecycleState.hidden);
    await tester.idle();
    expect(loading(), isFalse);
    lifecycle(AppLifecycleState.paused);
    await tester.pump(const Duration(seconds: 10));
    // Back in the foreground, by way of inactive, nothing more is read.
    for (final state in const [
      AppLifecycleState.hidden,
      AppLifecycleState.inactive,
      AppLifecycleState.resumed,
    ]) {
      lifecycle(state);
      await tester.idle();
      expect(loading(), isFalse, reason: '$state');
    }
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10));
    expect(session.searches, ['quay', 'quay']);

    // Choosing Messages while a failed read still waits for the cached
    // matches drops the retry too. This device knows enough people that they
    // are matched off the UI isolate, and that pass is held here.
    for (var i = 0; i < cachedPeopleInlineNames; i++) {
      cache.put(
        UserProfile(
          pubkey: 'f0${i.toRadixString(16).padLeft(62, '0')}',
          displayName: 'Wynn $i',
        ),
      );
    }
    final matched = Completer<void>();
    final inPlace = debugRunCachedPeopleMatch;
    addTearDown(() => debugRunCachedPeopleMatch = inPlace);
    var passes = 0;
    debugRunCachedPeopleMatch = (match) async {
      passes++;
      await matched.future;
      return match();
    };
    session.searches.clear();
    session.failures['quota'] = 503;
    await type('quota');
    await tester.pump(const Duration(milliseconds: 300));
    expect(session.searches, ['quota']);
    expect(passes, 1);
    await filter('Messages');
    expect(spinner, findsOneWidget);
    matched.complete();
    await tester.pump();
    expect(spinner, findsNothing);
    await tester.pump(const Duration(seconds: 10));
    expect(session.searches, ['quota']);
    debugRunCachedPeopleMatch = inPlace;
    await filter('All');

    // A single letter is searched like any other text, and every people
    // search asks the relay for 30, all of which reach the page's list.
    session.searches.clear();
    session.answers['sa'] = [
      for (var i = 0; i < 40; i++)
        _profile((0x60 + i).toRadixString(16) * 32, {
          'display_name': 'Sacha Person $i',
        }),
    ];
    await search('s');
    expect(_row(_sam), findsOneWidget);
    await search('sa');
    expect(session.searches, ['s', 'sa']);
    expect(session.limits, everyElement(30));
    expect(container.read(searchProvider).userResults, hasLength(30));

    // A name's words match in any order. Sam Rivera, listed for "sa", stays
    // from the keystroke for "rivera sam", and the Sachas go. The relay
    // finds only Zed, by something that is no name: the cached Sam Rivera
    // is listed, above them.
    session.answers['rivera sam'] = [
      _profile(_zed, {'display_name': 'Zed', 'nip05': 'rivera@example.org'}),
    ];
    final sachas = [
      for (var i = 0; i < 8; i++) (0x60 + i).toRadixString(16) * 32,
    ];
    await type('rivera sam');
    expect(session.searches.last, 'sa');
    expectListed([_sam], gone: sachas);
    await settle();
    expect(session.searches.last, 'rivera sam');
    expect(_inRow(_sam, 'Sam Rivera'), findsOneWidget);
    expect(top(_sam), lessThan(top(_zed)));
    // A verified full name matches the same way, and the last word may be
    // the start of one.
    await search('rao sa');
    expectListed([_verifiedSam], gone: [_sam]);
    // Every word but the last must be a whole word of the name.
    await search('riv sam');
    expectListed(const [], gone: [_sam, _verifiedSam]);
    expect(find.text("No results for 'riv sam'"), findsOneWidget);

    // Channels list above People, so the channel rows are in place from the
    // keystroke too. Desmond's row, kept while "des" loads, sits under the
    // design channel all along: it does not start at the top of the list and
    // drop when the debounce ends, where a tap would land on another row.
    session.answers['de'] = [
      _profile(_desmond, {'display_name': 'Desmond Okoro'}),
    ];
    session.answers['des'] = session.answers['de']!;
    await search('de');
    final design = find.byKey(const ValueKey('search-channel-row-$_designId'));
    final settled = top(_desmond);
    expect(tester.getTopLeft(design).dy, lessThan(settled));
    final desHeld = session.holds['des'] = Completer<void>();
    final rankings = debugSearchChannelsRanked;
    final namesMatched = debugSearchChannelNamesMatched;
    await type('des');
    expect(session.searches.last, 'de');
    expect(top(_desmond), settled);
    expect(tester.getTopLeft(design).dy, lessThan(settled));
    // The keystroke ranked the channels, once, and matched one name: the
    // design channel's, which "de" matched, and not the team channel's.
    expect(debugSearchChannelsRanked, rankings + 1);
    expect(debugSearchChannelNamesMatched, namesMatched + 1);
    // The debounce ends and the read is in flight: nothing has moved, and
    // the channel rows the keystroke ranked are not published again. Nor
    // are the channels ranked again: the list is the one the keystroke read.
    final ranked = container.read(searchProvider).channelResults;
    await tester.pump(const Duration(milliseconds: 300));
    expect(session.searches.last, 'des');
    expect(top(_desmond), settled);
    expect(container.read(searchProvider).channelResults, same(ranked));
    expect(debugSearchChannelsRanked, rankings + 1);
    desHeld.complete();
    await settle();
    expect(top(_desmond), settled);

    // Typing on aborts the read still in flight: nobody wants the relay's
    // answer to "sa" any more, so it stops downloading. An aborted read is
    // not sent again, and the new text is read once. No read before this one
    // was aborted: each had answered before the next keystroke.
    session.searches.clear();
    session.holds['sa'] = Completer<void>();
    session.holds['sal'] = Completer<void>();
    await type('sa');
    await tester.pump(const Duration(milliseconds: 300));
    expect(session.searches, ['sa']);
    expect(session.aborted, isEmpty);
    await type('sam');
    expect(session.aborted, ['sa']);
    await settle();
    await tester.pump(const Duration(seconds: 10));
    expect(session.searches, ['sa', 'sam']);
    expectListed([_sams[_exactSam], _sam, _sams[_teammate]]);
    // Clearing the field aborts the read in flight too.
    await type('sal');
    await tester.pump(const Duration(milliseconds: 300));
    await type('');
    expect(session.aborted, ['sa', 'sal']);
    await tester.pump(const Duration(seconds: 10));
    expect(session.searches, ['sa', 'sam', 'sal']);
    expect(spinner, findsNothing);

    // A leading "@" asks for a person: people are searched without it, and
    // the rows the text matches stay from the keystroke. Messages are still
    // searched by the typed text.
    await search('sam');
    final sams = [_sams[_exactSam], _sam, _sams[_teammate]];
    await type('@sam');
    expectListed(sams);
    await settle();
    expect(session.searches.last, 'sam');
    expect(session.messageSearches.last, '@sam');
    expectListed(sams);

    // A long paste asks for people by its first 100 characters, the most
    // the relay's people search takes, counted as the relay counts them.
    // Messages are searched by all of it.
    final paste = 'sam ${'𝒳' * 150}';
    await search(paste);
    expect(session.searches.last, 'sam ${'𝒳' * 96}');
    expect(session.messageSearches.last, paste);
    await search('@sam');
    expectListed(sams);

    // A leading "#" asks for a channel, and a bare "@" names nobody: people
    // go at the keystroke, nothing is asked about people, and the cached Sam
    // is not listed either.
    final asked = [...session.searches];
    final profilesRead = session.profileReads.length;
    await type('#sam');
    expectListed(const [], gone: [...sams, _verifiedSam]);
    await settle();
    expectListed(const [], gone: [...sams, _verifiedSam]);
    expect(session.messageSearches.last, '#sam');
    await search('@');
    expect(session.searches, asked);
    expect(session.profileReads, hasLength(profilesRead));

    // A pasted public key reads that one person's profile in place of the
    // search, and lists them, though no name of theirs matches the text. The
    // read goes through the profile cache, where the row's name lookup then
    // finds Pat: their profile is read once, not once for the row and again
    // for its name.
    int reads(String key) =>
        session.profileReads.where((read) => read == key).length;
    session.profiles[_pat] = _profile(_pat, {'display_name': 'Pat Quill'});
    session.profileReads.clear();
    await search(_npub(_pat));
    expect(_inRow(_pat, 'Pat Quill'), findsOneWidget);
    // Past the 50 ms the cache gathers the lookups of a frame for.
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_pat), 1);
    // They stay listed while the same key is typed again, with its "@", and
    // the cached profile answers: nothing more is read.
    await type('@${_npub(_pat)}');
    expect(_row(_pat), findsOneWidget);
    await settle();
    expect(_row(_pat), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_pat), 1);
    // The relay has no profile for Sam Rivera's key, but this device does,
    // and reads nothing for it.
    final read = [...session.profileReads];
    await search(_sam.toUpperCase());
    expect(_inRow(_sam, 'Sam Rivera'), findsOneWidget);
    expect(_row(_pat), findsNothing);
    // The viewer's own key lists nobody.
    session.profiles[viewer.public] = _profile(viewer.public, {
      'display_name': 'Viewer',
    });
    await search(viewer.public);
    expect(_row(viewer.public), findsNothing);
    // No profile read for either key, and no search.
    await tester.pump(const Duration(milliseconds: 100));
    expect(session.profileReads, read);
    expect(session.searches, asked);

    // A key's read the relay drops is sent again, as a dropped name search
    // is. It goes over the socket, where the relay ends a read with CLOSED
    // and a reason. Kit is found on the second read, 750 ms after the first,
    // and until then the spinner stays in place of "No results".
    session.profiles[_kit] = _profile(_kit, {'display_name': 'Kit Moss'});
    session.closes[_kit] = 'error: database unavailable';
    await type(_kit);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 749));
    expect(reads(_kit), 1);
    expect(spinner, findsOneWidget);
    expect(noResults, findsNothing);
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpAndSettle();
    expect(_inRow(_kit, 'Kit Moss'), findsOneWidget);
    expect(spinner, findsNothing);
    await tester.pump(const Duration(seconds: 10));
    expect(reads(_kit), 2);

    // Someone has named their profile as Remy's key. The start of the key
    // finds them, as the start of any name does. The keystroke that completes
    // the key lists only the person the key names: the other row goes at
    // once. It stays gone when the relay refuses the key's read, which keeps
    // the rows an earlier search listed, and this device does not know Remy.
    // A refused read is sent once.
    final keyStart = _remy.substring(0, 63);
    session.answers[keyStart] = [
      _profile(_namedAsRemy, {'display_name': _remy}),
    ];
    await search(keyStart);
    expect(_inRow(_namedAsRemy, _remy), findsOneWidget);
    session.closes[_remy] = 'restricted: not a member';
    await type(_remy);
    expect(_row(_namedAsRemy), findsNothing);
    await settle();
    expect(_row(_namedAsRemy), findsNothing);
    expect(find.text("No results for '$_remy'"), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    expect(reads(_remy), 1);

    // This device knows Tove Lund by their verified name alone, which is
    // enough to list them: their key reads nothing and waits for nothing.
    // The row is there when the debounce ends, with no spinner, though the
    // relay is out of reach and no read of their profile ends.
    final toveRead = session.profileHolds[_tove] = Completer<void>();
    await type(_tove);
    expect(_row(_tove), findsNothing);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(_inRow(_tove, 'Tove Lund'), findsOneWidget);
    expect(spinner, findsNothing);
    // The row's name lookup asks for the profile it lacks, as for any row:
    // one read. The relay refuses it, and the row stays, with nothing read
    // again.
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_tove), 1);
    session.closes[_tove] = 'restricted: not a member';
    toveRead.complete();
    await tester.pumpAndSettle();
    await tester.pump(const Duration(seconds: 10));
    expect(_inRow(_tove, 'Tove Lund'), findsOneWidget);
    expect(reads(_tove), 1);
    // Under Messages no row is shown, so nothing asks for the profile: the
    // key typed again reads nothing. Back under All the row is shown, and
    // its lookup reads the profile once more.
    await filter('Messages');
    await search(_npub(_tove));
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_tove), 1);
    await filter('All');
    expect(_inRow(_tove, 'Tove Lund'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_tove), 2);

    // The verified directory can name a person while a search of their key
    // is under way: the key's first read asks it about them. Nobody knows
    // Edda Holm, and the relay drops the first read of their profile. Their
    // verified name arrives during the wait before the second. That one
    // reads nothing, since a verified person is listed from the directory,
    // and lists them when the wait ends.
    final names =
        container.read(verifiedProfilesProvider.notifier) as _VerifiedNames;
    session.closes[_edda] = 'error: database unavailable';
    await type(_edda);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(reads(_edda), 1);
    expect(spinner, findsOneWidget);
    names.learn(_edda, 'Edda Holm');
    await tester.pump(const Duration(milliseconds: 750));
    await tester.pump();
    expect(_inRow(_edda, 'Edda Holm'), findsOneWidget);
    expect(spinner, findsNothing);
    expect(noResults, findsNothing);
    // The search read their profile once. The row's name lookup asks for it
    // once more, as for any row of a person the cache holds no profile for.
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_edda), 2);
    // Finn Aske's name arrives later, while the second read of their
    // profile is on its way. The relay holds no profile for them, and they
    // are listed when that read ends.
    session.closes[_finn] = 'error: database unavailable';
    await type(_finn);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    final finnRead = session.profileHolds[_finn] = Completer<void>();
    await tester.pump(const Duration(milliseconds: 750));
    expect(reads(_finn), 2);
    expect(_row(_finn), findsNothing);
    names.learn(_finn, 'Finn Aske');
    finnRead.complete();
    await tester.pumpAndSettle();
    expect(_inRow(_finn, 'Finn Aske'), findsOneWidget);
    expect(noResults, findsNothing);

    // A key's read is not sent again while the relay is rate limiting this
    // client. The session holds a socket read until the limit ends, however
    // long that is, and nothing typed meanwhile takes the read back. The
    // relay drops the first read of Lou's profile, and starts a limit of
    // 20 s during the wait before the second. That one is not sent: the
    // spinner settles when the wait ends, and nothing is read when the limit
    // does.
    session.profiles[_lou] = _profile(_lou, {'display_name': 'Lou Hart'});
    session.closes[_lou] = 'error: database unavailable';
    await type(_lou);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(reads(_lou), 1);
    expect(spinner, findsOneWidget);
    session.rateLimitFor(20);
    await tester.pump(const Duration(milliseconds: 750));
    expect(spinner, findsNothing);
    // A name search goes over HTTP, which the limit does not hold: one the
    // relay drops during the limit is still sent again.
    session.searches.clear();
    session.failures['lou'] = 503;
    await type('lou');
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(milliseconds: 750));
    expect(session.searches, ['lou', 'lou']);
    await tester.pump(const Duration(seconds: 30));
    expect(reads(_lou), 1);
    // A key's first read does wait a limit out, as the message search of
    // the same text does. Typed during another limit, Mio's key reads
    // nothing until the limit ends, and then lists them, with one read.
    session.profiles[_mio] = _profile(_mio, {'display_name': 'Mio Sand'});
    session.rateLimitFor(20);
    await type(_mio);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 19));
    expect(reads(_mio), 0);
    expect(_row(_mio), findsNothing);
    await tester.pump(const Duration(seconds: 1));
    await tester.pumpAndSettle();
    expect(_inRow(_mio, 'Mio Sand'), findsOneWidget);
    expect(spinner, findsNothing);
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_mio), 1);

    // Nor is a key's read sent again while the session's socket is down. The
    // session holds a read asked for then, and sends it when the next
    // connection authenticates, whatever has been typed since. The relay
    // drops the first read of Ora's profile, and the socket drops during the
    // wait before the second. That one is not sent: the spinner settles when
    // the wait ends, and nothing is read when the socket is back, 5 s later.
    session.profiles[_ora] = _profile(_ora, {'display_name': 'Ora Finch'});
    session.closes[_ora] = 'error: database unavailable';
    await type(_ora);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(reads(_ora), 1);
    expect(spinner, findsOneWidget);
    session.dropSocket();
    await tester.pump(const Duration(milliseconds: 750));
    expect(spinner, findsNothing);
    await tester.pump(const Duration(seconds: 5));
    session.restoreSocket();
    await tester.pump(const Duration(seconds: 10));
    expect(reads(_ora), 1);
    expect(_row(_ora), findsNothing);
    // A key's first read does wait for the socket, as the message search of
    // the same text does. Typed while it is down, Ora's key reads nothing
    // more until the connection is back, and then lists them.
    session.dropSocket();
    await type(_npub(_ora));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump(const Duration(seconds: 3));
    expect(reads(_ora), 1);
    expect(_row(_ora), findsNothing);
    session.restoreSocket();
    await tester.pumpAndSettle();
    expect(_inRow(_ora, 'Ora Finch'), findsOneWidget);
    expect(spinner, findsNothing);
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_ora), 2);

    // This device now knows more people than one turn of the event loop
    // reads: the profile cache is read 2,000 entries at a time, with a turn
    // between two slices, held here after the first. The relay has been
    // asked by then.
    String ines(int i) => 'f1${i.toRadixString(16).padLeft(62, '0')}';
    for (var i = 0; i < 2 * cachedPeopleSliceEntries; i++) {
      cache.put(UserProfile(pubkey: ines(i), displayName: 'Ines $i'));
    }
    final nextSlice = Completer<void>();
    final nextTurn = debugYieldCachedPeopleSlice;
    addTearDown(() => debugYieldCachedPeopleSlice = nextTurn);
    var sliceWaits = 0;
    debugYieldCachedPeopleSlice = () {
      sliceWaits++;
      return nextSlice.future;
    };
    session.searches.clear();
    await type('ines 39');
    await tester.pump(const Duration(milliseconds: 300));
    expect(sliceWaits, 1);
    expect(session.searches, ['ines 39']);
    // The next keystroke replaces that search, and its read of the cache
    // stops there: the slices left are not read for text nobody is waiting
    // on.
    await type('ines 3999');
    nextSlice.complete();
    await tester.pump();
    expect(sliceWaits, 1);
    // The new text's read goes on to the end of the cache, three slices
    // with two waits between them, and finds the last person in it.
    await settle();
    expect(sliceWaits, 3);
    expectListed([ines(3999)]);
    // A name search the relay drops keeps the cached matches it found: its
    // three retries read the cache no further.
    session.searches.clear();
    session.failures['ines 3997'] = 503;
    await search('ines 3997');
    expect(session.searches, hasLength(4));
    expect(sliceWaits, 5);
    expectListed([ines(3997)]);
    // The wait itself is a zero-length timer, which fake time delivers when
    // the debounce is pumped: no step needs a pump of its own for it.
    debugYieldCachedPeopleSlice = nextTurn;
    await type('ines 3998');
    await tester.pump(const Duration(milliseconds: 300));
    expectListed([ines(3998)]);

    // Another community has its own people. After a switch, text the last
    // community's page matches lists nobody.
    await search('sam');
    expectListed([_sam, _sams[_teammate], _sams[_newTeammate]]);
    final community =
        container.read(relayConfigProvider.notifier) as _Community;
    // The switch aborts the last community's read still in flight. The text
    // read is one that community's page matches, so the people kept for it
    // are listed when the switch comes: the aborted read must not carry
    // them into the new community.
    session.holds['sam p'] = Completer<void>();
    await type('sam p');
    await tester.pump(const Duration(milliseconds: 300));
    expectListed([_sams[_teammate], _sams[_newTeammate]]);
    community.switchTo('https://other.test');
    await tester.pump();
    expect(session.aborted.last, 'sam p');
    expect(container.read(searchProvider).userResults, isEmpty);
    await type('sam pe');
    expectListed(const [], gone: [..._sams, _sam, _verifiedSam]);
    // The viewer's key reads nothing here either, where no profile of theirs
    // is cached: they are never listed.
    session.profileReads.clear();
    await search(viewer.public);
    expect(_row(viewer.public), findsNothing);
    await tester.pump(const Duration(milliseconds: 100));
    expect(session.profileReads, isEmpty);
    // Back in the first community, the profile cache starts again, from the
    // profiles it saved: this device knows Pat from the earlier session
    // only. Their key lists them at once from that profile, though the relay
    // is out of reach and no read of it ends.
    community.switchTo('https://relay.test');
    await tester.pump();
    session.profileReads.clear();
    final patRead = session.profileHolds[_pat] = Completer<void>();
    await type(_npub(_pat));
    expect(_row(_pat), findsNothing);
    await tester.pump(const Duration(milliseconds: 300));
    await tester.pump();
    expect(_inRow(_pat, 'Pat Quill'), findsOneWidget);
    expect(spinner, findsNothing);
    // The saved profile is read again behind the row, once, and the row
    // stays when that read fails.
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_pat), 1);
    patRead.completeError(TimeoutException('profile read'));
    await tester.pumpAndSettle();
    expect(_inRow(_pat, 'Pat Quill'), findsOneWidget);
    // With the relay back, the key typed again reads the profile once more,
    // and after that answer it reads nothing.
    await search('@${_npub(_pat)}');
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_pat), 2);
    await search(_pat);
    expect(_inRow(_pat, 'Pat Quill'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 100));
    expect(reads(_pat), 2);
    cache.put(
      UserProfile(
        pubkey: _sam,
        displayName: 'Sam Rivera',
        nip05Handle: 'sam@example.org',
      ),
    );
    await search('river');
    expect(_row(_sam), findsOneWidget);

    // Opening a DM publishes to the relay. While the relay is out of reach
    // the tap says on Search that it failed, and Search stays as it was.
    final failed = find.descendant(
      of: find.byType(SearchPage),
      matching: find.text('Couldn’t open conversation'),
    );
    session.connected = false;
    await tester.tap(_row(_sam));
    await tester.pump();
    await tester.pump();
    expect(failed, findsOneWidget);
    expect(find.byType(ChannelDetailPage), findsNothing);
    expect(_row(_sam), findsOneWidget);
    expect(session.published, isEmpty);
    session.connected = true;

    // Tapping the cached row opens that person's DM, as a relay row does.
    await tester.tap(_row(_sam));
    await tester.pump();
    await tester.pump();
    // The pick is remembered as a recent search.
    expect(
      prefs.getStringList(
        'recent_searches_v1:https://relay.test:${viewer.public}',
      ),
      ['river'],
    );
    expect(session.published.single.kind, 41010);
    expect(session.published.single.tags, [
      ['p', _sam],
    ]);
    expect(
      tester
          .widget<ChannelDetailPage>(find.byType(ChannelDetailPage))
          .channel
          .id,
      _dmId,
    );

    // This screen is wide, so the conversation opened beside Search and
    // People is still on screen: a read the relay drops is sent again.
    jitter.unit = 0;
    session.searches.clear();
    session.failures['rivers'] = 503;
    await type('rivers');
    await tester.pump(const Duration(milliseconds: 300));
    expect(session.searches, ['rivers']);
    await tester.pump(const Duration(milliseconds: 500));
    expect(session.searches, ['rivers', 'rivers']);
    // Folded to a phone's width during the next wait, the conversation
    // covers Search, and the retry is dropped.
    tester.view.physicalSize = const Size(400, 3000);
    await tester.pump();
    expect(container.read(searchProvider).isLoading, isFalse);
    await tester.pump(const Duration(seconds: 10));
    expect(session.searches, ['rivers', 'rivers']);
    // Let the channel list's background refresh finish before teardown.
    await tester.pump(Duration.zero);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });
}

/// What Search opens over. It opens as Home opens it: as a route of its own,
/// in the pane where a conversation opens beside it on a wide screen and
/// over it on a compact one.
class _Home extends StatelessWidget {
  const _Home();

  @override
  Widget build(BuildContext context) => Center(
    child: TextButton(
      onPressed: () => Navigator.of(context).push(
        BottomUpPageRoute<void>(
          builder: (_) => const AdaptiveConversationDestination(
            listToolbarSlots: 1,
            child: SearchPage(),
          ),
          reducedMotion: false,
        ),
      ),
      child: const Text('Open search'),
    ),
  );
}

class _Community extends RelayConfigNotifier {
  _Community(this.nsec);

  final String nsec;

  @override
  RelayConfig build() => RelayConfig(baseUrl: 'https://relay.test', nsec: nsec);

  void switchTo(String baseUrl) =>
      state = RelayConfig(baseUrl: baseUrl, nsec: nsec);
}

/// The relay: a people directory that finds nobody unless the test says so,
/// and the viewer's two channels.
class _PeopleSession extends RecipientDirectorySession {
  _PeopleSession(this.viewer)
    : super(
        const {},
        // Counted in the test's fake time, as its timer is.
        rateLimit: RelayRateLimitGate(now: () => clock.now()),
      ) {
    // A session's socket is down until it connects, and this one never
    // connects a real one.
    debugSetSessionStatus(SessionStatus.connected);
  }

  // Completed when the socket that dropped is connected again.
  Completer<void>? _socketBack;

  /// The session's socket drops. Until it is back the session holds every
  /// socket read asked of it, and says so
  /// ([RelaySessionHeldReads.holdsReads]).
  void dropSocket() {
    debugSetSessionStatus(SessionStatus.disconnected);
    _socketBack = Completer<void>();
  }

  /// The next connection has authenticated: the session sends the reads it
  /// still holds.
  void restoreSocket() {
    debugSetSessionStatus(SessionStatus.connected);
    _socketBack?.complete();
    _socketBack = null;
  }

  /// The relay rate limits this client for [seconds], as it does when it
  /// ends a read with `rate-limited:` and a time to retry in.
  void rateLimitFor(int seconds) => rateLimit!.activate(seconds);

  final String viewer;
  final published = <NostrEvent>[];

  /// Whether a publish reaches the relay. One that does not fails as the
  /// session fails it while its socket is down.
  var connected = true;

  /// Each channel's metadata (kind 39000) and roster (kind 39002).
  late final _channels = {
    _dmId: (
      [
        ['name', 'DM'],
        ['t', 'dm'],
        ['private'],
        ['p', viewer],
        ['p', _sam],
      ],
      [viewer, _sam],
    ),
    _teamId: (
      [
        ['name', 'team'],
        ['t', 'stream'],
        ['public'],
      ],
      [viewer, _sams[_teammate]],
    ),
    _designId: (
      [
        ['name', 'design'],
        ['t', 'stream'],
        ['public'],
      ],
      [viewer],
    ),
  };

  /// [pubkey] is now a member of [channelId].
  void join(String channelId, String pubkey) =>
      _channels[channelId]!.$2.add(pubkey);

  List<NostrEvent> _channelEvents(int kind, Iterable<String> ids) => [
    for (final id in ids)
      if (_channels[id] case (final metadata, final members)?)
        NostrEvent(
          id: '$id-$kind',
          pubkey: 'relay',
          createdAt: 1700000000,
          kind: kind,
          tags: [
            ['d', id],
            if (kind == 39000)
              ...metadata
            else
              for (final member in members) ['p', member, '', 'member'],
          ],
          content: '',
          sig: '',
        ),
  ];

  /// Every read and write the app sent.
  var requests = 0;

  /// The limit each people search asked for.
  final limits = <int>[];

  /// The text each message search asked for.
  final messageSearches = <String>[];

  /// The relay's kind:0 profile for a public key, and each key one was read
  /// for, over the socket or the HTTP bridge.
  final profiles = <String, NostrEvent>{};
  final profileReads = <String>[];

  /// The CLOSED reason the next read of a key's profile over the socket ends
  /// with.
  final closes = <String, String>{};

  /// The next read of a key's profile over the socket waits for this, as a
  /// read sent while the socket is down waits, and fails if this does.
  final profileHolds = <String, Completer<void>>{};

  @override
  Future<List<NostrEvent>> searchProfiles(
    String query, {
    int limit = 50,
    Duration timeout = const Duration(seconds: 8),
    Future<void>? abort,
  }) {
    requests++;
    limits.add(limit);
    return super.searchProfiles(
      query,
      limit: limit,
      timeout: timeout,
      abort: abort,
    );
  }

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) {
    requests++;
    // The channel list asks for every roster that names the viewer.
    final rosters = filters.any(
      (filter) =>
          filter.kinds.contains(39002) &&
          (filter.tags['#p']?.contains(viewer) ?? false) &&
          filter.until == null,
    );
    if (rosters) return Future.value(_channelEvents(39002, _channels.keys));
    // One person's profile, asked for by key.
    if (filters case [
      NostrFilter(kinds: [0], authors: [final key], search: null),
    ]) {
      profileReads.add(key);
      return Future.value([?profiles[key]]);
    }
    return super.queryRelay(filters, timeout: timeout);
  }

  /// The connection is this fake's: the app leaving the foreground does not
  /// drop it, and coming back opens no socket.
  @override
  void onAppPaused() {}

  @override
  void onAppResumed() {}

  /// The viewer has no read state yet.
  @override
  Future<List<NostrEvent>> fetchReadStateSnapshot({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    requests++;
    return const [];
  }

  @override
  Future<NostrEvent> publish(
    NostrEvent event, {
    Duration timeout = const Duration(seconds: 8),
    Future<bool> Function()? mayPublish,
  }) async {
    requests++;
    if (!connected) throw RelayNotConnectedError();
    published.add(event);
    return NostrEvent(
      id: event.id,
      pubkey: event.pubkey,
      createdAt: event.createdAt,
      kind: event.kind,
      tags: event.tags,
      content: 'response:${jsonEncode({'channel_id': _dmId, 'created': true})}',
      sig: event.sig,
    );
  }

  @override
  Future<List<NostrEvent>> fetchHistory(
    NostrFilter filter, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    // The session sends no socket read while the relay rate limits it: each
    // one waits for the limit to end.
    if (rateLimit!.isActive) await rateLimit!.wait();
    // Nor does it send one while its socket is down. It holds the read for
    // the next connection, inside the read's own timeout: a read still held
    // when that ends fails, and is not sent.
    if (_socketBack case final back?) {
      final sent = await Future.any([
        back.future.then((_) => true),
        Future.delayed(timeout, () => false),
      ]);
      if (!sent) {
        throw RelayTimeoutException(
          RelayCall.history,
          'Relay history request timed out after $timeout',
          timeout,
        );
      }
    }
    requests++;
    if (filter.search case final text?) messageSearches.add(text);
    // The profile cache's batch read: kind:0 by author.
    if (filter case NostrFilter(
      kinds: [0],
      authors: final authors?,
      search: null,
    )) {
      profileReads.addAll(authors);
      for (final key in authors) {
        if (profileHolds.remove(key) case final hold?) await hold.future;
      }
      for (final key in authors) {
        if (closes.remove(key) case final reason?) {
          throw RelayClosedException(RelayCall.history, reason);
        }
      }
      return [for (final key in authors) ?profiles[key]];
    }
    final ids = filter.tags['#d'] ?? const <String>[];
    return [
      for (final kind in const [39000, 39002])
        if (filter.kinds.contains(kind)) ..._channelEvents(kind, ids),
    ];
  }
}

/// The verified names this device holds, as a completed relay read left them.
class _VerifiedNames extends VerifiedProfilesNotifier {
  _VerifiedNames(this.names);

  final Map<String, VerifiedProfile> names;

  @override
  Map<String, VerifiedProfile> build() => names;

  /// A read of the relay that ends now names one more person.
  void learn(String pubkey, String displayName) => state = {
    ...state,
    pubkey: VerifiedProfile(
      displayName: displayName,
      username: displayName.toLowerCase().replaceAll(' ', '.'),
      issuerLabel: 'Example Org',
      verifiedAt: 1,
      checked: true,
      multipleIssuers: false,
    ),
  };

  @override
  void track(Iterable<String> pubkeys) {}
}

class _Viewer extends ProfileNotifier {
  _Viewer(this.pubkey);

  final String pubkey;

  @override
  Future<UserProfile?> build() async =>
      UserProfile(pubkey: pubkey, displayName: 'Viewer');
}
