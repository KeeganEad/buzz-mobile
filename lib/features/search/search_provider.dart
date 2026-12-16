import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/relay/relay.dart';
import '../channels/channel.dart';
import '../channels/channel_management_provider.dart';
import '../channels/channels_provider.dart';
import 'name_match.dart';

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
/// that a settled query is ranked once while its channel list stays the same.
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

  // The channel rows last ranked, with the text and the channel list they
  // were ranked for and every channel that text matched. The list and its
  // channels are replaced, never changed in place, so the same list and text
  // rank to the same rows, and longer text matches among the same channels.
  RankedChannels? _ranked;

  // Bumped by every new query, clear and rebuild. A lookup writes its result
  // only while its generation is current, so a late reply to an earlier query,
  // even one with the same text, cannot settle the current spinner.
  int _generation = 0;

  @override
  SearchState build() {
    // Watch relayConfig so search state resets on a community or identity
    // switch: myPubkeyProvider derives from its nsec.
    ref.watch(relayConfigProvider);
    _generation++;
    _messagesPending = false;
    _usersPending = false;
    _directoryLoad = null;
    _directoryAttempted = false;
    _forgetRankedChannels();
    // Channel rows are ranked once per query, so live channel events never
    // reorder rows under a finger: they only update the shown rows' content.
    // Rows are ranked again when the set of channels or their names change
    // (the first load, a directory install, a rename); the directory status
    // for this community also drives the spinner.
    ref.listen(channelsProvider, (previous, next) {
      final channels = next.asData?.value;
      if (channels == null) return;
      // A ranking for a replaced list is never reused or narrowed (both need
      // the same list object); drop it so it does not keep that list alive.
      if (!identical(channels, _ranked?.list)) _forgetRankedChannels();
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
    ref.onDispose(() {
      _debounce?.cancel();
    });
    return const SearchState.initial();
  }

  void search(String query) {
    _debounce?.cancel();

    final trimmed = query.trim();
    if (trimmed.isEmpty) {
      clear();
      return;
    }

    final generation = ++_generation;
    // Pending from the keystroke, so a channel-list change during the
    // debounce cannot show "No results" before the lookups start.
    _messagesPending = true;
    _usersPending = true;
    state = SearchState(query: trimmed, isLoading: true);

    _debounce = Timer(const Duration(milliseconds: 300), () {
      _executeSearch(trimmed, generation);
    });
  }

  void _executeSearch(String query, int generation) {
    if (generation != _generation) return;

    // Like desktop, a bare "#" lists joined channels without the directory.
    if (_searchesOpenChannels(query)) _loadDirectory();
    _refreshChannels();
    _searchMessages(query, generation);
    _searchUsers(query, generation);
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

  /// People asked of the directory search: more than [searchPeopleShown],
  /// so archived people the page leaves out do not leave it short.
  static const _peopleSearchLimit = 3 * searchPeopleShown;

  Future<void> _searchUsers(String query, int generation) async {
    List<DirectoryUser>? users;
    try {
      users = await ref
          .read(channelActionsProvider)
          .searchUsers(query, limit: _peopleSearchLimit);
    } catch (_) {
      // User search failure is non-critical — keep existing results.
    }
    if (!ref.mounted || generation != _generation) return;
    _usersPending = false;
    state = state.copyWith(userResults: users, isLoading: _isLoading);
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
  /// the channel list are the same, so a directory status change or a load
  /// that installs nothing does not rank a settled query again. Text typed
  /// on to the last text matches only the channels that text matched
  /// ([RankedChannels.of]); any other text, and any text over a new channel
  /// list, costs one pass over the list.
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

  /// The channel list the kept ranking was made for, if any.
  @visibleForTesting
  Iterable<Channel>? get debugRankedList => _ranked?.list;

  /// Publishes the channel rows and spinner for the current query.
  void _refreshChannels() {
    if (state.query.isEmpty) return;
    state = state.copyWith(
      channelResults: _rankedChannels(state.query),
      // The notice clears when another caller loads the directory.
      channelSearchFailed: _directoryFailed,
      isLoading: _isLoading,
    );
  }

  void clear() {
    _debounce?.cancel();
    _generation++;
    _messagesPending = false;
    _usersPending = false;
    _forgetRankedChannels();
    state = const SearchState.initial();
  }
}

final searchProvider = NotifierProvider<SearchNotifier, SearchState>(
  SearchNotifier.new,
);
