import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/identity_archives/identity_archives.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/relay/read_retry.dart';
import '../../shared/relay/relay.dart';
import '../../shared/utils/string_utils.dart';
import '../../shared/verified_profiles/verified_profile_directory.dart';
import '../channels/channel.dart';
import '../channels/channel_management_provider.dart';
import '../channels/channels_provider.dart';
import 'name_match.dart';
import 'people_bands.dart';
import 'people_rank.dart';

@immutable
class SearchHit {
  final String eventId;
  final String content;
  final int kind;
  final String pubkey;
  final String? channelId;
  final String? channelName;
  final int createdAt;
  final double score;
  final List<List<String>> tags;

  const SearchHit({
    required this.eventId,
    required this.content,
    required this.kind,
    required this.pubkey,
    this.channelId,
    this.channelName,
    required this.createdAt,
    required this.score,
    this.tags = const [],
  });

  factory SearchHit.fromJson(Map<String, dynamic> json) => SearchHit(
    eventId: json['event_id'] as String,
    content: json['content'] as String? ?? '',
    kind: json['kind'] as int? ?? 9,
    pubkey: json['pubkey'] as String,
    channelId: json['channel_id'] as String?,
    channelName: json['channel_name'] as String?,
    createdAt: json['created_at'] as int? ?? 0,
    score: (json['score'] as num?)?.toDouble() ?? 0.0,
    tags:
        (json['tags'] as List<dynamic>?)
            ?.map((t) => (t as List<dynamic>).map((e) => e as String).toList())
            .toList() ??
        const [],
  );
}

@immutable
class SearchState {
  final String query;
  final List<SearchHit> messageResults;
  final List<DirectoryUser> userResults;
  final List<Channel> channelResults;
  final bool isLoading;
  final String? error;

  /// The open-channel directory failed to load, so channel results may be
  /// missing open channels the user has not joined.
  final bool channelSearchFailed;

  const SearchState({
    this.query = '',
    this.messageResults = const [],
    this.userResults = const [],
    this.channelResults = const [],
    this.isLoading = false,
    this.error,
    this.channelSearchFailed = false,
  });

  const SearchState.initial()
    : query = '',
      messageResults = const [],
      userResults = const [],
      channelResults = const [],
      isLoading = false,
      error = null,
      channelSearchFailed = false;

  SearchState copyWith({
    String? query,
    List<SearchHit>? messageResults,
    List<DirectoryUser>? userResults,
    List<Channel>? channelResults,
    bool? isLoading,
    String? error,
    bool? channelSearchFailed,
  }) => SearchState(
    query: query ?? this.query,
    messageResults: messageResults ?? this.messageResults,
    userResults: userResults ?? this.userResults,
    channelResults: channelResults ?? this.channelResults,
    isLoading: isLoading ?? this.isLoading,
    error: error ?? this.error,
    channelSearchFailed: channelSearchFailed ?? this.channelSearchFailed,
  );
}

/// The channel name text a search [query] matches: lowercased, without a
/// leading "#".
String _channelNeedle(String query) =>
    query.trim().toLowerCase().replaceFirst(RegExp(r'^#'), '');

/// Whether [query] searches open channels. A bare "#" does not, as on desktop.
bool _searchesOpenChannels(String query) => _channelNeedle(query).isNotEmpty;

/// The text a trimmed search [query] asks people for, as desktop search
/// does: the query without one leading "@". Null when it asks for nobody: a
/// leading "#" asks for a channel, and a bare "@" names no one.
///
/// People are asked for by at most the first [profileSearchQueryMax] code
/// points, the longest text the relay's people search takes, so a long paste
/// costs the relay and the ranking no more than that many.
String? _peopleText(String query) {
  if (query.startsWith('#')) return null;
  final text = query.startsWith('@') ? query.substring(1).trim() : query;
  if (text.isEmpty) return null;
  // A string has no more code points than UTF-16 units.
  if (text.length <= profileSearchQueryMax) return text;
  return String.fromCharCodes(
    text.runes.take(profileSearchQueryMax),
  ).trimRight();
}

/// Most channel rows one query shows, ranked best first.
const searchChannelResultLimit = 8;

/// Most people rows one query shows.
const searchPeopleShown = 8;

/// Ranks [channels] for a search [query] with the same rules as desktop
/// (buzz-app `SearchResults.tsx` and `store.ts` `searchPublic`): name match
/// rank first, an archived channel half a step behind a live one, then joined
/// channels in list order before open ones by name. A bare "#" lists joined
/// channels only, since desktop does not search open channels for it.
///
/// The query is prepared once ([MatchNeedle]), so the pass costs the query's
/// length once and then each channel its name's length: a long paste is no
/// dearer per channel than a short query.
List<Channel> rankSearchChannels(Iterable<Channel> channels, String query) =>
    rankChannelsByNeedle(channels, MatchNeedle(_channelNeedle(query)));

/// [rankSearchChannels] for a query already prepared as [needle].
@visibleForTesting
List<Channel> rankChannelsByNeedle(
  Iterable<Channel> channels,
  MatchNeedle needle,
) => RankedChannels.of(channels, needle).rows;

/// How many times channels have been ranked for a search, so a test can pin
/// that a settled query reuses the rows its keystroke ranked.
@visibleForTesting
int debugSearchChannelsRanked = 0;

/// How many channel names those rankings have matched against a query, so a
/// test can pin that text typed on matches only the names the text before it
/// matched.
@visibleForTesting
int debugSearchChannelNamesMatched = 0;

/// How many pairs of matching channels those rankings have compared, so a
/// test can pin that the matches are not sorted.
@visibleForTesting
int debugSearchChannelComparisons = 0;

typedef _RankedChannel = ({Channel channel, double rank, int order});

/// Orders a matching channel, not yet a row, against the row [other]: below
/// zero when it lists first.
int _compareRanked(
  Channel channel,
  double rank,
  int order,
  _RankedChannel other,
) {
  debugSearchChannelComparisons++;
  final byRank = rank.compareTo(other.rank);
  if (byRank != 0) return byRank;
  // Joined channels win ties and keep the list's order.
  if (channel.isMember != other.channel.isMember) {
    return channel.isMember ? -1 : 1;
  }
  if (channel.isMember) return order.compareTo(other.order);
  final byName = channel.name.compareTo(other.channel.name);
  return byName != 0 ? byName : channel.id.compareTo(other.channel.id);
}

bool _isLeadSurrogate(int unit) => unit & 0xFC00 == 0xD800;

/// The channels of one list that one query matches, and the rows it shows.
@visibleForTesting
class RankedChannels {
  const RankedChannels._(this.list, this.needle, this.matched, this.rows);

  /// Ranks [channels] for [needle]: one pass over the list, which matches
  /// each visible channel's name.
  ///
  /// The pass is over [narrowing]'s matches alone when that ranked the same
  /// list object for text this needle's text starts with. A name that
  /// matches the longer text holds the shorter text's letters in order, so
  /// it matched then too, and a channel list and its channels are replaced,
  /// never changed in place. Empty text matches every name and narrows
  /// nothing; it also lists joined channels only.
  ///
  /// The rows are the [searchChannelResultLimit] best matches, kept in order
  /// as the pass goes: a match costs one comparison when it is not among
  /// them and at most that limit when it is. The matches are never sorted.
  ///
  /// Once there are [searchChannelResultLimit] rows and each holds the text
  /// as a part of its name, a name that holds only the text's letters cannot
  /// be a row: it ranks [MatchRank.wordRuns] at best, behind all of them.
  /// From then on such a name is matched without the word-run search, which
  /// for text of whole BMP characters is a read of its UTF-16 units. It is
  /// still one of [matched], and the rows only get better, so the search is
  /// not wanted again in this pass.
  factory RankedChannels.of(
    Iterable<Channel> channels,
    MatchNeedle needle, {
    RankedChannels? narrowing,
  }) {
    debugSearchChannelsRanked++;
    final narrowed =
        narrowing != null &&
        identical(narrowing.list, channels) &&
        narrowing.needle.joined.isNotEmpty &&
        needle.text.startsWith(narrowing.needle.text) &&
        // Half a character that the new text completes was a letter of the
        // old text and is not one of the new.
        !_isLeadSurrogate(
          narrowing.needle.joined.codeUnitAt(
            narrowing.needle.joined.length - 1,
          ),
        );
    final bare = needle.text.isEmpty;
    final matched = <Channel>[];
    final best = <_RankedChannel>[];
    for (final channel in narrowed ? narrowing.matched : channels) {
      if (channel.isDm) continue;
      // An archived channel stays findable only by its members.
      final visible = channel.isArchived || bare
          ? channel.isMember
          : channel.visibility == 'open' || channel.isMember;
      if (!visible) continue;
      debugSearchChannelNamesMatched++;
      final match = matchNeedleRank(
        channel.name,
        needle,
        wordRuns:
            best.length < searchChannelResultLimit ||
            best.last.rank >= MatchRank.wordRuns,
      );
      if (match == null) continue;
      final order = matched.length;
      matched.add(channel);
      final rank = match + (channel.isArchived ? 0.5 : 0.0);
      // From the worst row up. A match that ties a row lists after it.
      var at = best.length;
      while (at > 0 && _compareRanked(channel, rank, order, best[at - 1]) < 0) {
        at--;
      }
      if (at == searchChannelResultLimit) continue;
      best.insert(at, (channel: channel, rank: rank, order: order));
      if (best.length > searchChannelResultLimit) best.removeLast();
    }
    return RankedChannels._(channels, needle, matched, [
      for (final entry in best) entry.channel,
    ]);
  }

  /// The channel list ranked, by identity.
  final Iterable<Channel> list;

  /// The text ranked for.
  final MatchNeedle needle;

  /// Every channel [needle] matched, in [list]'s order.
  final List<Channel> matched;

  /// The channel rows, best first.
  final List<Channel> rows;
}

class SearchNotifier extends Notifier<SearchState> {
  Timer? _debounce;

  // The relay lookups still running for the current query. The spinner shows
  // only while one of them, or a directory load, is pending, so the last
  // lookup to finish settles it regardless of which results came back empty.
  bool _messagesPending = false;
  bool _usersPending = false;

  // The directory load this search started, until its future completes. The
  // shared directory status is not enough: production marks it loading only
  // after memberships arrive, and loaded before the new list is installed.
  // A rebuild drops it, so a load from an earlier community cannot settle a
  // newer one.
  Object? _directoryLoad;

  // This search has loaded, or tried to load, the directory. Until then an
  // unloaded directory is not a failure to report.
  bool _directoryAttempted = false;

  // The relationship bands the last people search ranked by, with the channel
  // list that search read and the roster map the bands were built from. Both
  // are replaced, never changed in place.
  PeopleBands _bands = PeopleBands.none;
  List<Channel>? _bandChannels;
  Map<String, List<ChannelMember>>? _bandRosters;

  // The channel rows last ranked, with the text and the channel list they
  // were ranked for and every channel that text matched. The list and its
  // channels are replaced, never changed in place, so the same list and text
  // rank to the same rows, and longer text matches among the same channels.
  RankedChannels? _ranked;

  // The relay's page for the last people search it answered. While the next
  // read runs, and after one fails, the people on it whom the typed text
  // still matches stay listed.
  List<DirectoryUser> _peoplePage = const [];

  // Whether People is on screen. It is unless the page says otherwise
  // ([setPeopleShown]).
  bool _peopleShown = true;

  // The wait before a failed people search is sent again, while one is
  // pending. It completes with whether to send it.
  Timer? _retryTimer;
  Completer<bool>? _retryWait;

  // Completed when the people search now running, with its retries, is no
  // longer wanted, so a read of it still in flight stops downloading.
  Completer<void>? _peopleRead;

  // Bumped by every new query, clear, rebuild and dispose. A lookup writes
  // its result only while its generation is current, so a late reply to an
  // earlier query, even one with the same text, cannot settle the current
  // spinner.
  int _generation = 0;

  @override
  SearchState build() {
    // Watch relayConfig so search state resets on a community or identity
    // switch: myPubkeyProvider derives from its nsec.
    ref.watch(relayConfigProvider);
    _generation++;
    _endRetryWait(retry: false);
    _messagesPending = false;
    _usersPending = false;
    _directoryLoad = null;
    _directoryAttempted = false;
    // Another community or identity relates to other people.
    _bands = PeopleBands.none;
    _bandChannels = null;
    _bandRosters = null;
    // And its people must not be listed here.
    _peoplePage = const [];
    _forgetRankedChannels();
    // Channel rows are ranked for a query, at its keystroke and when its
    // debounce ends, so live channel events never reorder rows under a
    // finger: they only update the shown rows' content.
    // Rows are ranked again when the set of channels or their names change
    // (the first load, a directory install, a rename); the directory status
    // for this community also drives the spinner.
    ref.listen(channelsProvider, (previous, next) {
      final channels = next.asData?.value;
      if (channels == null) return;
      final before = previous?.asData?.value;
      if (before == null || !_sameChannels(before, channels)) {
        _refreshChannels();
      } else {
        _updateShownChannels(channels);
      }
    });
    ref.listen(
      channelDirectoryLoadStatusProvider,
      (_, _) => _refreshChannels(),
    );
    // Offline, a directory load fails at once. Load it again on reconnect, so
    // the failure clears without another query.
    ref.listen(relaySessionProvider, (previous, next) {
      if (next.status == SessionStatus.connected &&
          previous?.status != SessionStatus.connected &&
          _directoryFailed) {
        retryChannels();
      }
    });
    // Runs before each rebuild too, so a community or identity switch also
    // aborts the read still in flight.
    ref.onDispose(() {
      // First, and not left to the rebuild: a switch runs this at once and
      // rebuilds later, and until then the notifier still counts as mounted.
      // The read aborted below ends in between, and would otherwise publish
      // the last community's people into the next one's state.
      _generation++;
      _debounce?.cancel();
      _endRetryWait(retry: false);
      _abortPeopleRead();
    });
    return const SearchState.initial();
  }

  void search(String query) {
    _debounce?.cancel();
    // The text a retry was waiting to ask for again is no longer wanted, nor
    // is the answer to a read of it still in flight.
    _endRetryWait(retry: false);
    _abortPeopleRead();

    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      clear();
      return;
    }

    // Messages and channels are searched by the typed text.
    final people = _peopleText(trimmed);
    final generation = ++_generation;
    // Pending from the keystroke, so a channel-list change during the
    // debounce cannot show "No results" before the lookups start.
    _messagesPending = true;
    _usersPending = people != null;
    // The people an earlier query listed stay while this text matches them,
    // so People does not empty between keystrokes. Still loading, so "No
    // results" waits for the relay as before. Text that asks for nobody
    // lists nobody.
    //
    // Channels list above People, so their rows are ranked here too, not
    // when the debounce ends: the kept people would otherwise sit at the top
    // of the list and drop under a finger as the channels came back.
    state = SearchState(
      query: trimmed,
      isLoading: true,
      channelResults: _rankedChannels(trimmed),
      userResults: people == null
          ? const []
          : _unchangedPeople(
              rankSearchPeople(
                people,
                limit: _peopleSearchLimit,
                stale: _earlierPeople,
                verified: ref.read(verifiedProfilesProvider),
                profiles: ref.read(userCacheProvider),
                // As the last search ranked them: a keystroke reads no roster.
                bands: _bands,
              ),
            ),
    );

    _debounce = Timer(const Duration(milliseconds: 300), () {
      _executeSearch(trimmed, people, generation);
    });
  }

  /// Runs the lookups for the typed [query], and for the [people] text when
  /// the query asks for people.
  void _executeSearch(String query, String? people, int generation) {
    if (generation != _generation) return;

    // Like desktop, a bare "#" lists joined channels without the directory.
    if (_searchesOpenChannels(query)) _loadDirectory();
    _refreshChannels();
    _searchMessages(query, generation);
    if (people != null) _searchUsers(people, generation);
  }

  bool get _isLoading =>
      _messagesPending ||
      _usersPending ||
      (_searchesOpenChannels(state.query) &&
          (_directoryLoad != null ||
              _directoryStatus == ChannelDirectoryLoadStatus.loading));

  /// This community's directory status, or null when the status describes
  /// another community or no load has started.
  ChannelDirectoryLoadStatus? get _directoryStatus {
    final directory = ref.read(channelDirectoryLoadStatusProvider);
    final scope = channelDirectoryScope(
      ref.read(relayConfigProvider).baseUrl,
      ref.read(myPubkeyProvider),
    );
    return directory.scope == scope ? directory.status : null;
  }

  /// Whether this community's directory is not loaded and no load for it is
  /// running: it failed, or a newer channel refresh retired the load.
  bool get _directoryMissing => switch (_directoryStatus) {
    ChannelDirectoryLoadStatus.loaded ||
    ChannelDirectoryLoadStatus.loading => false,
    _ => true,
  };

  /// Whether this search loaded the directory for the current query and it
  /// did not load. An earlier failure stays hidden while the next load runs.
  bool get _directoryFailed =>
      _searchesOpenChannels(state.query) &&
      _directoryAttempted &&
      _directoryLoad == null &&
      _directoryMissing;

  /// Loads the directory again after it failed, like desktop's Retry channels.
  void retryChannels() {
    _loadDirectory();
    _refreshChannels();
  }

  /// Loads the open-channel directory so search also finds open channels the
  /// user has not joined, as desktop search does.
  void _loadDirectory() {
    if (_directoryLoad != null) return;
    final load = _directoryLoad = Object();
    _directoryAttempted = true;
    final channels = ref.read(channelsProvider.notifier);
    Future<void> ensure() => channels.ensureDirectoryLoaded();
    unawaited(
      ensure()
          .then((_) {
            // A membership refresh that starts during the load retires it.
            // Nothing failed, so the load ends with no status for this
            // community, or idle. Load it again once; if that is retired
            // too, search offers Retry instead of looping. A relay error
            // ends in error and is not retried automatically.
            if (!ref.mounted ||
                _directoryLoad != load ||
                !_directoryMissing ||
                _directoryStatus == ChannelDirectoryLoadStatus.error) {
              return null;
            }
            return ensure();
          })
          .catchError((Object error) {
            debugPrint(
              '[SearchNotifier] channel directory load failed: $error',
            );
          })
          .whenComplete(() {
            if (!ref.mounted || _directoryLoad != load) return;
            _directoryLoad = null;
            _refreshChannels();
          }),
    );
  }

  Future<void> _searchMessages(String query, int generation) async {
    try {
      final session = ref.read(relaySessionProvider.notifier);
      final events = await session.fetchHistory(
        NostrFilter(
          kinds: const [9, 40002, 45001, 45003],
          search: query,
          limit: 20,
        ),
      );

      // Channel-name lookup from the cached channels list — not all hits
      // will have a known channel (e.g. ones we're not a member of).
      final channelsById = {
        for (final c
            in ref.read(channelsProvider).asData?.value ?? const <Channel>[])
          c.id: c.name,
      };

      final hits = events
          .map(
            (e) => SearchHit(
              eventId: e.id,
              content: e.content,
              kind: e.kind,
              pubkey: e.pubkey,
              channelId: e.channelId,
              channelName: e.channelId != null
                  ? channelsById[e.channelId!]
                  : null,
              createdAt: e.createdAt,
              score: 0.0,
              tags: e.tags,
            ),
          )
          .toList();

      if (!ref.mounted || generation != _generation) return;
      _messagesPending = false;
      state = state.copyWith(messageResults: hits, isLoading: _isLoading);
    } catch (e) {
      if (!ref.mounted || generation != _generation) return;
      _messagesPending = false;
      state = state.copyWith(isLoading: _isLoading, error: e.toString());
    }
  }

  /// People asked of the directory search, as desktop search asks, and kept
  /// for the page: more than [searchPeopleShown], so archived people the
  /// page leaves out do not leave it short.
  static const _peopleSearchLimit = 30;

  /// The people an earlier query listed, for [rankSearchPeople] to keep
  /// where the typed text still matches: the last answered relay page in
  /// relay order, then the rows now shown, which add the cached people. At
  /// most twice [_peopleSearchLimit] rows.
  List<DirectoryUser> get _earlierPeople => [
    ..._peoplePage,
    ...state.userResults,
  ];

  /// [people], or the rows already published when they would render the
  /// same: unchanged rows are never republished.
  List<DirectoryUser> _unchangedPeople(List<DirectoryUser> people) =>
      _samePeople(state.userResults, people) ? state.userResults : people;

  /// Lists the relay's people for [query], a people text, with the cached
  /// people it did not return, best name match first ([rankSearchPeople]).
  /// For a public key that person's profile is read instead, through the
  /// profile cache ([ChannelActions.searchUsers]): at most one request, and
  /// none when the cache holds the profile or the person is verified. A
  /// verified person with no cached profile is not in that answer: the
  /// cached lookup lists them, with no read to wait for. Each retry of a
  /// key's read makes that lookup again, so a person verified since the
  /// first read is listed too.
  ///
  /// A read the connection or the relay dropped is sent again quietly, as
  /// desktop search does ([ReadRetries]): at most three more requests, and
  /// only while People is on screen ([setPeopleShown]). None is sent later
  /// than [readRetryWindow] after the first read, however late its wait
  /// ends, and a public key's read is not sent again while the session
  /// would hold it ([_retryWouldWait]). The spinner stays until
  /// the last of them ends, so "No results" never shows before rows that are
  /// on the way.
  ///
  /// A keystroke, clearing the field, a community or identity switch and
  /// dispose abort a read still in flight ([_abortPeopleRead]), and an
  /// aborted read is not sent again.
  ///
  /// The profile caches are read here, once per settled query, and never
  /// watched: people rows are a snapshot per query, as channel rows are, so a
  /// profile arriving later costs nothing and joins on the next keystroke.
  Future<void> _searchUsers(String query, int generation) async {
    // Started before the relay read and awaited after it, so a large cache
    // delays the request by one slice of it at most. The relay's rows wait
    // for the lookup and are published once, with the cached matches in
    // place: a second publish would move rows under a finger. The wait is
    // short, since the pass is linear in the cached names whatever the text's
    // length.
    var cachedLookup = _cachedPeople(query, generation);
    var retrying = false;
    final retries = ReadRetries(
      random: ref.read(peopleRetryJitterProvider),
      stopwatch: ref.read(peopleRetryStopwatchProvider)(),
    );
    final superseded = _peopleRead = Completer<void>();
    while (true) {
      List<DirectoryUser>? relay;
      Object? failure;
      try {
        relay = await ref
            .read(channelActionsProvider)
            .searchUsers(
              query,
              limit: _peopleSearchLimit,
              abort: superseded.future,
            );
      } catch (error) {
        // User search failure is non-critical: the people listed while it ran
        // stay, and the cached matches still show.
        failure = error;
      }
      // A retry of a public key's read looks its owner up again, once the
      // read has ended. The verified directory is asked about a key when it
      // is first read, and may have named its owner since: the retry then
      // answers with no row and reads nothing, for this lookup to list them.
      // Two map reads. A name search keeps the matches its first lookup
      // found.
      if (retrying && typedPublicKey(query) != null) {
        cachedLookup = _cachedPeople(query, generation);
      }
      final cached = await cachedLookup;
      if (!ref.mounted || generation != _generation) return;
      // Decided after the cached matches, not when the read failed: People
      // may have left the screen while they were found, and [setPeopleShown]
      // had no wait to end then.
      final wait = failure != null && _peopleShown
          ? retries.waitAfter(failure)
          : null;
      _usersPending = wait != null;
      // An answer replaces the earlier rows, whoever is on it. A failed read
      // keeps them, and the page they came from.
      final earlier = relay == null ? _earlierPeople : const <DirectoryUser>[];
      if (relay != null) _peoplePage = relay;
      _publishPeople(
        _unchangedPeople(
          rankSearchPeople(
            query,
            limit: _peopleSearchLimit,
            relay: relay ?? const [],
            stale: earlier,
            cached: cached,
            // The search has just named any verified people it found.
            verified: ref.read(verifiedProfilesProvider),
            // A row's title is the cached name, where the cache has one.
            profiles: ref.read(userCacheProvider),
            bands: _peopleBands(),
          ),
        ),
      );
      if (wait == null) return;
      final retry = await _waitToRetry(wait);
      if (!ref.mounted || generation != _generation) return;
      // The window is checked again here, not only when the wait was chosen:
      // a timer held back, by a busy isolate or a suspended app, fires late.
      if (!retry || retries.isPastWindow || _retryWouldWait(query)) {
        // People left the screen during the wait, the wait ended too late
        // for the read to be sent again, or the session would hold the read.
        _usersPending = false;
        _publishPeople(state.userResults);
        return;
      }
      retrying = true;
    }
  }

  /// Whether the session would hold a retry of the people read for [query]
  /// in place of sending it ([RelaySessionHeldReads.holdsReads]). It holds a
  /// public key's read, which goes over the socket, while the relay rate
  /// limits it and while its socket is down, and then sends it whatever has
  /// been typed since: that read takes no abort. A name search goes over
  /// HTTP, which neither holds.
  ///
  /// Asked in the turn the retry would be sent in, so no limit can start and
  /// no socket can drop between this answer and the session's own check. A
  /// key's first read is not asked about: it waits, as the message search of
  /// the same text does.
  bool _retryWouldWait(String query) =>
      typedPublicKey(query) != null &&
      ref.read(relaySessionProvider.notifier).holdsReads;

  /// Publishes [people] and the spinner, unless both are as published.
  void _publishPeople(List<DirectoryUser> people) {
    final isLoading = _isLoading;
    if (identical(people, state.userResults) && isLoading == state.isLoading) {
      return;
    }
    state = state.copyWith(userResults: people, isLoading: isLoading);
  }

  /// The page reports whether People is on screen: its active filter lists
  /// People, no route or conversation covers the page, the page is not
  /// closing or gone, and the app is visible, which an inactive app still
  /// is. A failed people search is retried only while it is. Otherwise its
  /// rows would not be seen, so no retry is sent, one that is waiting is
  /// dropped, and the spinner settles without it. People coming back on
  /// screen does not send the read again: the next keystroke does.
  void setPeopleShown(bool shown) {
    _peopleShown = shown;
    if (!shown) _endRetryWait(retry: false);
  }

  /// Stops the people read in flight, if any: its answer is no longer wanted.
  /// The search that sent it ends at its next generation check.
  void _abortPeopleRead() {
    _peopleRead?.complete();
    _peopleRead = null;
  }

  /// Waits [wait] before a retry. Completes with true when the read is to be
  /// sent again, or false as soon as [_endRetryWait] abandons it.
  Future<bool> _waitToRetry(Duration wait) {
    final pending = _retryWait = Completer<bool>();
    _retryTimer = Timer(wait, () => _endRetryWait(retry: true));
    return pending.future;
  }

  /// Ends the wait before a retry, if one is pending. The waiting search
  /// resumes in a later microtask, never inside this call.
  void _endRetryWait({required bool retry}) {
    _retryTimer?.cancel();
    _retryTimer = null;
    final pending = _retryWait;
    _retryWait = null;
    pending?.complete(retry);
  }

  /// How closely the viewer relates to people, for ranking: built when a
  /// people search ranks its rows, and reused while the roster map is the
  /// same object and the channel list gives the same bands
  /// ([sameBandChannels]); a live message replaces the list without changing
  /// them. Neither is watched, so a channel or roster change costs nothing
  /// until the next search. [peopleBands] bounds a rebuild at
  /// [peopleBandsEntryLimit] entries.
  PeopleBands _peopleBands() {
    // A reload keeps the previous community's list in AsyncLoading; only
    // installed data belongs to this search's community.
    final channels =
        ref.read(channelsProvider).asData?.value ?? const <Channel>[];
    final rosters = ref.read(channelsProvider.notifier).cachedMemberRosters;
    final before = _bandChannels;
    _bandChannels = channels;
    if (identical(rosters, _bandRosters) &&
        before != null &&
        sameBandChannels(before, channels)) {
      return _bands;
    }
    _bandRosters = rosters;
    return _bands = peopleBands(
      channels: channels,
      rosters: rosters,
      viewer: ref.read(currentPubkeyProvider),
    );
  }

  /// The cached people [query] matches: one linear pass over the profile
  /// caches, read a slice at a time so that a large cache holds up no frame
  /// ([findCachedPeople]). The pass stops at its next slice once the search
  /// of [generation] is no longer the current one. A cache that cannot be
  /// read or matched finds nobody, and the relay's rows still show.
  Future<List<CachedPersonMatch>> _cachedPeople(
    String query,
    int generation,
  ) async {
    try {
      return await findCachedPeople(
        query,
        profiles: ref.read(userCacheProvider),
        verified: ref.read(verifiedProfilesProvider),
        self: ref.read(currentPubkeyProvider),
        archived: ref.read(hiddenArchivedIdentitiesProvider),
        superseded: () => !ref.mounted || generation != _generation,
      );
    } catch (error) {
      debugPrint('[SearchNotifier] cached people lookup failed: $error');
      return const [];
    }
  }

  /// Whether [a] and [b] would render the same people rows in the same order.
  static bool _samePeople(List<DirectoryUser> a, List<DirectoryUser> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final before = a[i];
      final after = b[i];
      if (identical(before, after)) continue;
      if (before.pubkey != after.pubkey ||
          before.displayName != after.displayName ||
          before.avatarUrl != after.avatarUrl ||
          before.nip05Handle != after.nip05Handle ||
          before.isAgent != after.isAgent) {
        return false;
      }
    }
    return true;
  }

  /// Whether [a] and [b] hold the same channels under the same names, so a
  /// query would match the same ones. A rename, as a directory check can
  /// install, changes the matches.
  static bool _sameChannels(List<Channel> a, List<Channel> b) {
    if (a.length != b.length) return false;
    final names = {for (final channel in a) channel.id: channel.name};
    return b.every(
      (channel) =>
          names.containsKey(channel.id) && names[channel.id] == channel.name,
    );
  }

  /// Shows each shown channel's latest content (membership, member count,
  /// name) in the rows' existing order.
  void _updateShownChannels(List<Channel> channels) {
    final shown = state.channelResults;
    if (shown.isEmpty) return;
    final byId = {for (final channel in channels) channel.id: channel};
    final updated = [for (final row in shown) byId[row.id] ?? row];
    for (var i = 0; i < shown.length; i++) {
      if (!identical(updated[i], shown[i])) {
        state = state.copyWith(channelResults: updated);
        return;
      }
    }
  }

  /// The channel rows [query] lists, ranked as [rankSearchChannels] ranks
  /// them. The rows last ranked are returned as they are while the text and
  /// the channel list are the same, so the debounce does not rank again what
  /// the keystroke ranked. Text typed on to the last text matches only the
  /// channels that text matched ([RankedChannels.of]); any other text, and
  /// any text over a new channel list, costs one pass over the list.
  List<Channel> _rankedChannels(String query) {
    // A reload keeps the previous community's list in AsyncLoading; only
    // installed data belongs to this search's community.
    final channels =
        ref.read(channelsProvider).asData?.value ?? const <Channel>[];
    final text = _channelNeedle(query);
    final last = _ranked;
    if (last != null &&
        identical(channels, last.list) &&
        text == last.needle.text) {
      return last.rows;
    }
    final ranked = RankedChannels.of(
      channels,
      MatchNeedle(text),
      narrowing: last,
    );
    _ranked = ranked;
    return ranked.rows;
  }

  void _forgetRankedChannels() => _ranked = null;

  /// Publishes the channel rows and spinner for the current query, unless
  /// they are as published: the keystroke has usually ranked the same rows.
  void _refreshChannels() {
    if (state.query.isEmpty) return;
    final ranked = _rankedChannels(state.query);
    final channels = _sameRows(state.channelResults, ranked)
        ? state.channelResults
        : ranked;
    // The notice clears when another caller loads the directory.
    final failed = _directoryFailed;
    final isLoading = _isLoading;
    if (identical(channels, state.channelResults) &&
        failed == state.channelSearchFailed &&
        isLoading == state.isLoading) {
      return;
    }
    state = state.copyWith(
      channelResults: channels,
      channelSearchFailed: failed,
      isLoading: isLoading,
    );
  }

  /// Whether [a] and [b] hold the same channel objects in the same order. A
  /// channel whose content changed is another object.
  static bool _sameRows(List<Channel> a, List<Channel> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!identical(a[i], b[i])) return false;
    }
    return true;
  }

  void clear() {
    _debounce?.cancel();
    _endRetryWait(retry: false);
    _abortPeopleRead();
    _generation++;
    _messagesPending = false;
    _usersPending = false;
    _peoplePage = const [];
    _forgetRankedChannels();
    state = const SearchState.initial();
  }
}

/// Draws the jitter of the waits before a failed people search is sent again
/// ([ReadRetries]). Tests supply it, so a wait's length is known.
final peopleRetryJitterProvider = Provider<Random>((ref) => Random());

/// Makes the stopwatch that measures [readRetryWindow] for a people search
/// ([ReadRetries]): a monotonic one, which a change of the system clock does
/// not move. Tests supply one that follows their fake time, which a real
/// stopwatch does not.
final peopleRetryStopwatchProvider = Provider<Stopwatch Function()>(
  (ref) => Stopwatch.new,
);

final searchProvider = NotifierProvider<SearchNotifier, SearchState>(
  SearchNotifier.new,
);
