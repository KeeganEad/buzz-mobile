import 'dart:convert';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_detail_page.dart';
import 'package:buzz/features/channels/channels_provider.dart';
import 'package:buzz/features/profile/profile_provider.dart';
import 'package:buzz/features/search/search_page.dart';
import 'package:buzz/features/search/search_provider.dart';
import 'package:buzz/shared/identity_archives/identity_archives.dart';
import 'package:buzz/shared/me/me_sync.dart';
import 'package:buzz/shared/profile/user_cache_provider.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:buzz/shared/verified_profiles/verified_profile.dart';
import 'package:buzz/shared/verified_profiles/verified_profile_directory.dart';
import 'package:buzz/shared/widgets/buzz_loading_indicator.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:shared_preferences/shared_preferences.dart';

import '../../helpers/recipient_directory_session.dart';
import '../../helpers/widget_helpers.dart';

// Main Search lists the people the relay returns for the query together with
// the people this device already knows, so a coworker the relay's page misses
// is still found. The page, the search notifier, the channel actions and the
// profile cache are real; only the relay session and stored state are faked.

const _dmId = 'dm-sam';

// Cached on this device, and never on the relay's page.
final _sam = 'a1' * 32;
final _sriv = 'a2' * 32;
final _verifiedSam = 'a3' * 32;
final _agent = 'a4' * 32;

// More archived matches than search keeps, each a better match for "rivera"
// than Sam Rivera.
final _archived = [
  for (var i = 0; i < 24; i++) (0x10 + i).toRadixString(16) * 32,
];

// Found only by the relay.
final _ace = 'c1' * 32;
final _zed = 'c2' * 32;

NostrEvent _profile(String pubkey, Map<String, String> content) => NostrEvent(
  id: '$pubkey-profile',
  pubkey: pubkey,
  createdAt: 1700000000,
  kind: 0,
  tags: const [],
  content: jsonEncode(content),
  sig: 'sig',
);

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
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();

    await tester.pumpWidget(
      WidgetHelpers.testable(
        overrides: [
          relayConfigProvider.overrideWith(() => _Community(viewer.nsec)),
          relaySessionProvider.overrideWith(() => session),
          channelsProvider.overrideWith(_NoChannels.new),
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
            }),
          ),
          savedPrefsProvider.overrideWithValue(prefs),
          meGroupsProvider.overrideWith((ref) => const Stream.empty()),
        ],
        child: const SearchPage(),
      ),
    );
    await tester.pumpAndSettle();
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
      ..put(UserProfile(pubkey: viewer.public, displayName: 'Rivera Viewer'))
      ..put(
        UserProfile(
          pubkey: _agent,
          displayName: 'Rivera Bot',
          ownerPubkey: viewer.public,
        ),
      );

    final spinner = find.byType(BuzzLoadingIndicator);
    Future<void> search(String query) async {
      await tester.enterText(find.byType(TextField), query);
      // The keystroke's frame, then the debounce.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.pumpAndSettle();
      expect(spinner, findsNothing);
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
    session.answers['sriv'] = [
      _profile(_zed, {'display_name': 'Zed', 'nip05': 'sriv@example.org'}),
      _profile(_ace, {'display_name': 'Ace', 'name': 'sriv'}),
    ];
    await search('sriv');
    double top(String pubkey) => tester.getTopLeft(_row(pubkey)).dy;
    expect(top(_sriv), lessThan(top(_ace)));
    expect(top(_ace), lessThan(top(_zed)));
    // Without a NIP-05 handle the cached row shows the short key.
    expect(_inRow(_sriv, shortPubkey(_sriv)), findsOneWidget);

    // A surname that is only in a verified name still finds its person.
    await search('sam r');
    expect(_row(_sam), findsOneWidget);
    expect(_row(_verifiedSam), findsOneWidget);
    expect(_row(_sriv), findsNothing);

    // The relay fails: the cached match still shows, with no error and no
    // endless spinner.
    session.failures['river'] = 503;
    await search('river');
    expect(_row(_sam), findsOneWidget);
    expect(find.text("No results for 'river'"), findsNothing);
    // One relay read per settled query, however it ended.
    expect(session.searches, ['rivera', 'sriv', 'sam r', 'river']);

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
    // Let the channel list's background refresh finish before teardown.
    await tester.pump(Duration.zero);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });
}

class _Community extends RelayConfigNotifier {
  _Community(this.nsec);

  final String nsec;

  @override
  RelayConfig build() => RelayConfig(baseUrl: 'https://relay.test', nsec: nsec);
}

/// The relay: a people directory that finds nobody unless the test says so,
/// and the DM the viewer opens with Sam.
class _PeopleSession extends RecipientDirectorySession {
  _PeopleSession(this.viewer) : super(const {});

  final String viewer;
  final published = <NostrEvent>[];

  /// Every read and write the app sent.
  var requests = 0;

  @override
  Future<List<NostrEvent>> searchProfiles(
    String query, {
    int limit = 50,
    Duration timeout = const Duration(seconds: 8),
  }) {
    requests++;
    return super.searchProfiles(query, limit: limit, timeout: timeout);
  }

  @override
  Future<List<NostrEvent>> queryRelay(
    List<NostrFilter> filters, {
    Duration timeout = const Duration(seconds: 8),
  }) {
    requests++;
    return super.queryRelay(filters, timeout: timeout);
  }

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
    requests++;
    final dm = filter.tags['#d']?.contains(_dmId) ?? false;
    return [
      if (dm && filter.kinds.contains(39000))
        _dmEvent(39000, [
          ['name', 'DM'],
          ['t', 'dm'],
          ['private'],
          ['p', viewer],
          ['p', _sam],
        ]),
      if (dm && filter.kinds.contains(39002))
        _dmEvent(39002, [
          ['p', viewer, '', 'member'],
          ['p', _sam, '', 'member'],
        ]),
    ];
  }
}

NostrEvent _dmEvent(int kind, List<List<String>> tags) => NostrEvent(
  id: 'dm-$kind',
  pubkey: 'relay',
  createdAt: 1700000000,
  kind: kind,
  tags: [
    ['d', _dmId],
    ...tags,
  ],
  content: '',
  sig: '',
);

/// The verified names this device holds, as a completed relay read left them.
class _VerifiedNames extends VerifiedProfilesNotifier {
  _VerifiedNames(this.names);

  final Map<String, VerifiedProfile> names;

  @override
  Map<String, VerifiedProfile> build() => names;

  @override
  void track(Iterable<String> pubkeys) {}
}

class _NoChannels extends ChannelsNotifier {
  @override
  Future<List<Channel>> build() async => [];
}

class _Viewer extends ProfileNotifier {
  _Viewer(this.pubkey);

  final String pubkey;

  @override
  Future<UserProfile?> build() async =>
      UserProfile(pubkey: pubkey, displayName: 'Viewer');
}
