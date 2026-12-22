import 'dart:async';
import 'dart:math';

import 'package:clock/clock.dart';
import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../activity/feed_item.dart';
import '../agents/is_quiet_agent_message.dart';
import '../relay/relay.dart';
import '../relay/relay_author_provider.dart' show ReaderGroupMentions;
import '../relay/relay_document.dart';
import '../verified_profiles/verified_profile_directory.dart';
import 'reader_mentions.dart';

/// The kinds Activity reads mentions of, which the relay's mentions filter is
/// asked for where it takes them.
const _mentionKinds = [9, 40002, 1, 45001, 45003];

/// The relay's filter reads group mentions over the window it is given.
const _lookBack = Duration(days: 30);

/// Most rows one read keeps, as Activity's own mentions read.
const _limit = 50;

/// Most pages read past quiet agent messages, as Activity's own refill.
const _maxPages = 3;

/// The mentions of the reader the relay's mentions filter returns, its
/// groups' included, where the relay advertises `live_mentions.reader_groups`:
/// read over HTTP history and followed by one live REQ, per relay and viewer,
/// apart from Activity's own reads, which stay as on main. The rows are the
/// last read that succeeded: a failed read keeps them, and a live mention
/// reads them again. Empty without the descriptor, which sends nothing.
/// The relay's mention rows, whether a read of them has ever loaded, and
/// whether the last one failed (a failed read keeps the rows it showed).
typedef ReaderMentionRows = ({List<FeedItem> rows, bool loaded, bool failed});

/// Where the group read stands, for everything that judges what Activity
/// lacks: its empty states, Home's count and caught-up state, the badge, and
/// how far a read mark may reach.
enum GroupReadStatus {
  /// Nothing is missing: the relay has no group read, or it has loaded.
  settled,

  /// Not known yet: the relay's document is unread, or the first read is out.
  pending,

  /// The last read failed, and none has loaded since; any rows an earlier
  /// read loaded stay on show.
  failed,
}

/// The one check of whether Activity may count on knowing the reader's group
/// mentions. Settled once the relay's document is read and has no group read
/// (exactly main), or takes none of Activity's kinds, or once a group read has
/// loaded. Until then, only what is shown may be marked read, and nothing
/// may say Activity is empty or caught up.
final groupReadStatusProvider = Provider<GroupReadStatus>((ref) {
  final document = ref.watch(relayDocumentProvider);
  // Asks for the document on each connection.
  final reader = ref.watch(readerGroupMentionsProvider);
  if (document == null) {
    // Until the first read of it answers; a failed one is a failed read.
    return ref.watch(relayDocumentReadFailedProvider)
        ? GroupReadStatus.failed
        : GroupReadStatus.pending;
  }
  if (!_inPlay(reader)) return GroupReadStatus.settled;
  // The document it came from is gone since: failed until a read of it
  // answers, its rows still on show.
  if (ref.watch(relayDocumentLostProvider)) return GroupReadStatus.failed;
  final rows = ref.watch(readerMentionRowsProvider);
  // A failed read is failed until one succeeds, the rows it kept on show,
  // as a failed refresh of Activity's own sources leaves it incomplete.
  if (rows.failed) return GroupReadStatus.failed;
  return rows.loaded ? GroupReadStatus.settled : GroupReadStatus.pending;
});

/// What an empty Unreads says while [groupReadOfflineProvider].
const groupReadOfflineText =
    'No connection. Unreads will update when you’re back online.';

/// Whether the relay can't be reached: a connection failed or was lost, and
/// none has been made since. A first connection still being made is not.
/// Until then a pending group read has nothing to wait for but a connection.
final groupReadOfflineProvider = Provider<bool>(
  (ref) => ref.watch(
    relaySessionProvider.select(
      (session) =>
          session.status != SessionStatus.connected &&
          session.reconnectAttempt > 0,
    ),
  ),
);

/// The stricter check for read marks that reach past what is shown (a
/// thread or conversation marker, a channel frontier): the group read is
/// settled and its rows are current, with no read waiting, out or failed
/// since. Asked at the moment of the mark, so a live mention never makes
/// anything shown flicker.
bool groupReadMarksMayReachPast(Ref ref) =>
    _marksMayReachPast(ref.read(groupReadStatusProvider), () {
      return ref.read(readerMentionRowsProvider.notifier).current;
    }, ref.read(readerGroupMentionsProvider));

/// [groupReadMarksMayReachPast] for a widget.
bool groupReadMarksMayReachPastFrom(WidgetRef ref) =>
    _marksMayReachPast(ref.read(groupReadStatusProvider), () {
      return ref.read(readerMentionRowsProvider.notifier).current;
    }, ref.read(readerGroupMentionsProvider));

/// Whether the relay has a group read of Activity's kinds; without one,
/// everything behaves as on main.
bool groupReadInPlayFrom(WidgetRef ref) =>
    _inPlay(ref.read(readerGroupMentionsProvider));

bool _inPlay(ReaderGroupMentions? reader) =>
    reader != null && _mentionKinds.any(reader.kinds.contains);

bool _marksMayReachPast(
  GroupReadStatus status,
  bool Function() current,
  ReaderGroupMentions? reader,
) {
  if (status != GroupReadStatus.settled) return false;
  // No group read, or none of Activity's kinds: main.
  if (!_inPlay(reader)) return true;
  return current();
}

/// Reads again what the group read needs: the relay's document when there
/// is none (its read failed, or has not answered), and the rows. As a pull
/// to refresh or Retry asks; nothing waits on it.
void refreshGroupRead(WidgetRef ref) {
  if (ref.read(relayDocumentProvider) == null ||
      ref.read(relayDocumentLostProvider)) {
    unawaited(
      ref.read(verifiedProfilesProvider.notifier).refreshRelayDocument(),
    );
  }
  unawaited(ref.read(readerMentionRowsProvider.notifier).refresh());
}

class ReaderMentionRowsNotifier extends Notifier<ReaderMentionRows> {
  void Function()? _unsubscribe;
  Timer? _reread;

  /// Changes with each relay, viewer and connection: what an older one
  /// started (a read, a live callback) is dropped.
  int _generation = 0;
  ({String myPk, ReaderGroupMentions reader})? _active;

  // One read at a time, and one more queued behind it, as Activity's own
  // refresh is: only a newer read replaces the rows.
  Future<void>? _readInFlight;
  int? _readGeneration;
  bool _readQueued = false;

  /// The relay closed the live stream and it is being retried. What was lost
  /// is unknown until the read made on its return ends.
  bool _liveInterrupted = false;

  /// A failed read was not reported, for the read queued behind it.
  bool _failureDeferred = false;

  @override
  ReaderMentionRows build() {
    ref.watch(relayConfigProvider.select((config) => config.baseUrl));
    final myPk = ref.watch(myPubkeyProvider);
    final reader = ref.watch(readerGroupMentionsProvider);
    _stop();
    final generation = _generation;
    ref.onDispose(_stop);
    // A relay that takes none of Activity's mention kinds has nothing to
    // add: an inactive, settled source, which reads and follows nothing.
    if (myPk == null ||
        reader == null ||
        !_mentionKinds.any(reader.kinds.contains)) {
      return (rows: const [], loaded: true, failed: false);
    }
    // Each connection subscribes and reads afresh; the rows read last stay
    // through a disconnect.
    void start() {
      _stop();
      _active = (myPk: myPk, reader: reader);
      // Each connection's read settles the source again: until it answers,
      // what was missed while away is unknown. The rows stay on show.
      if (state.loaded || state.failed) {
        state = (rows: state.rows, loaded: false, failed: false);
      }
      unawaited(_subscribe(_generation, myPk, reader));
      unawaited(_queueRead(_generation));
    }

    ref.listen(
      relaySessionProvider.select(
        (session) => session.status == SessionStatus.connected,
      ),
      (_, connected) => connected ? start() : _stop(),
    );
    if (ref.read(relaySessionProvider).status == SessionStatus.connected) {
      Future.microtask(() {
        if (generation == _generation) start();
      });
    }
    return (rows: const [], loaded: false, failed: false);
  }

  /// Reads the rows again, as a pull to refresh asks. Nothing waits on it.
  Future<void> refresh() =>
      _active == null ? Future.value() : _queueRead(_generation);

  /// Whether the rows are what the relay holds as of now: connected, no live
  /// mention is waiting for its read (from the notification on, through the debounce),
  /// no read is out or queued, and the last one did not fail. Only then may a
  /// read mark reach past the messages shown.
  bool get current =>
      // A live connection whose reads are tracked: while disconnected, what
      // arrives is unknown until the next connection's read answers.
      _active != null &&
      _reread == null &&
      _readInFlight == null &&
      !_liveInterrupted &&
      !state.failed;

  void _stop() {
    _generation++;
    _failureDeferred = false;
    _liveInterrupted = false;
    _active = null;
    _unsubscribe?.call();
    _unsubscribe = null;
    _reread?.cancel();
    _reread = null;
  }

  Future<void> _queueRead(int generation) {
    if (generation != _generation) return Future.value();
    _readQueued = true;
    final inFlight = _readInFlight;
    if (_readGeneration == generation && inFlight != null) return inFlight;
    _readGeneration = generation;
    return _readInFlight = _drainReads(generation);
  }

  Future<void> _drainReads(int generation) async {
    try {
      do {
        _readQueued = false;
        final active = _active;
        if (active == null) return;
        await _read(generation, active.myPk, active.reader);
      } while (_readQueued && generation == _generation);
    } finally {
      if (_readGeneration == generation) {
        _readInFlight = null;
        _readGeneration = null;
        _readQueued = false;
      }
    }
  }

  /// The live REQ, alone as NIP-LM requires. A mention reads the rows again,
  /// debounced as Activity's own live refresh is.
  ///
  /// A stream the relay closes and the session retries resumes from about the
  /// newest event it saw, but the relay takes events signed up to 15 minutes
  /// earlier, so a lost one may never come back live. The rows are read again
  /// at once, and again when the stream is back or refused for good, for what
  /// was lost in between.
  Future<void> _subscribe(
    int generation,
    String myPk,
    ReaderGroupMentions reader,
  ) async {
    final filter = reader.filter(
      myPk,
      kinds: _mentionKinds,
      limit: min(100, reader.maxHistoryLimit),
      since: clock.now().millisecondsSinceEpoch ~/ 1000 - 5,
    );
    if (filter.kinds.isEmpty) return;
    try {
      final unsubscribe = await ref
          .read(relaySessionProvider.notifier)
          .subscribeWithStatus(
            filter,
            (_) {
              if (generation != _generation) return;
              _reread?.cancel();
              _reread = Timer(const Duration(milliseconds: 50), () {
                _reread = null;
                unawaited(_queueRead(generation));
              });
            },
            onStatusChanged: (status) => _noteInterrupted(
              generation,
              status == RelaySubscriptionStatus.retrying,
            ),
            onClosed: (_) => _noteInterrupted(generation, false),
          );
      if (generation != _generation) {
        unsubscribe();
        return;
      }
      _unsubscribe = unsubscribe;
    } catch (error) {
      debugPrint('[ReaderMentions] live subscription failed: $error');
    }
  }

  /// Reads the rows as an interruption of the live stream begins and ends, not
  /// at each retry between.
  void _noteInterrupted(int generation, bool interrupted) {
    if (generation != _generation || interrupted == _liveInterrupted) return;
    _liveInterrupted = interrupted;
    // A read already due for what the stream delivered is this one: its delay
    // gives history the time to have it that any live mention gets.
    if (_reread == null) unawaited(_queueRead(generation));
  }

  /// One HTTP history read of the relay's filter over [_lookBack], paged past
  /// quiet agent messages over HTTP only. Replaces the rows when every page
  /// it needed loaded; otherwise they stay as they were.
  Future<void> _read(
    int generation,
    String myPk,
    ReaderGroupMentions reader,
  ) async {
    final filter = reader.filter(
      myPk,
      kinds: _mentionKinds,
      limit: _limit,
      since: clock.now().subtract(_lookBack).millisecondsSinceEpoch ~/ 1000,
    );
    if (filter.kinds.isEmpty) return;
    final session = ref.read(relaySessionProvider.notifier);
    final rows = <NostrEvent>[];
    try {
      var page = await session.queryRelay([filter]);
      for (var i = 0; generation == _generation; i++) {
        rows.addAll(page.where((event) => !isQuietAgentMessage(event.tags)));
        if (page.length < _limit || rows.length >= _limit || i >= _maxPages) {
          break;
        }
        final last = (page..sort(_relayOrder)).last;
        page = await session.queryRelay([
          NostrFilter(
            kinds: filter.kinds,
            tags: filter.tags,
            limit: _limit,
            since: filter.since,
            until: last.createdAt,
            extensions: {'before_id': last.id},
          ),
        ]);
      }
    } catch (error) {
      debugPrint('[ReaderMentions] history read failed: $error');
      if (generation != _generation) return;
      // On a first load or reconnect (pending), one read queued behind a
      // failed one decides: until it answers, it stays pending. A second
      // failure in a row is reported, however many reads are queued, and a
      // warm refresh's failure at once.
      if (_readQueued && !_failureDeferred && !state.loaded) {
        _failureDeferred = true;
        return;
      }
      if (!state.failed) {
        state = (rows: state.rows, loaded: state.loaded, failed: true);
      }
      return;
    }
    if (generation != _generation) return;
    _failureDeferred = false;
    final me = myPk.toLowerCase();
    final next = [
      for (final event in rows.take(_limit))
        if (event.pubkey.toLowerCase() != me)
          FeedItem(
            id: event.id,
            kind: event.kind,
            pubkey: event.pubkey,
            content: event.content,
            createdAt: event.createdAt,
            channelId: event.channelId,
            channelName: '',
            tags: event.tags,
            category: 'mention',
          ),
    ];
    // Unchanged rows keep their list, so a reconnect's read rebuilds no
    // merge of them.
    final same = listEquals(
      [for (final r in state.rows) r.id],
      [for (final r in next) r.id],
    );
    // A first load or reconnect stays pending through a read queued
    // behind it: until that answers, what it will find is unknown.
    if (_readQueued && !state.loaded) {
      state = (rows: same ? state.rows : next, loaded: false, failed: false);
      return;
    }
    if (!same || !state.loaded || state.failed) {
      state = (rows: same ? state.rows : next, loaded: true, failed: false);
    }
  }

  static int _relayOrder(NostrEvent a, NostrEvent b) {
    final time = b.createdAt.compareTo(a.createdAt);
    return time != 0 ? time : a.id.compareTo(b.id);
  }
}

final readerMentionRowsProvider =
    NotifierProvider<ReaderMentionRowsNotifier, ReaderMentionRows>(
      ReaderMentionRowsNotifier.new,
    );
