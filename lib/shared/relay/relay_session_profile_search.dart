part of 'relay_session.dart';

/// The longest query and the largest limit `POST /profiles/search` accepts.
const _profileSearchQueryMax = 100;
const _profileSearchLimitMax = 100;

extension on RelaySessionNotifier {
  /// [RelaySessionNotifier.searchProfiles]: the relay's name search, or
  /// NIP-50 where the relay or the request rules it out.
  Future<List<NostrEvent>> _searchProfiles(
    String query, {
    required int limit,
    required Duration timeout,
    required Future<void>? abort,
  }) async {
    final text = query.trim();
    final relay = _snapshotConfig.baseUrl;
    final fallback = _profileSearchFallback;
    if (text.isNotEmpty &&
        text.runes.length <= _profileSearchQueryMax &&
        limit >= 1 &&
        limit <= _profileSearchLimitMax &&
        (fallback == null ||
            fallback.relay != relay ||
            !_now().isBefore(fallback.until))) {
      try {
        final events = await _postForEvents(
          '/profiles/search',
          {'query': text, 'limit': limit},
          timeout: timeout,
          abort: abort,
        );
        return [
          for (final event in events)
            if (event.kind == 0 || event.kind == verifiedProfileKind) event,
        ];
      } on RelayException catch (error) {
        if (error.statusCode != 404 && error.statusCode != 405) rethrow;
        _profileSearchFallback = (
          relay: relay,
          until: _now().add(RelaySessionNotifier.profileSearchRetry),
        );
      }
    }
    // [RelaySessionNotifier.queryRelay]'s request, which [abort] can also
    // stop.
    return _postForEvents(
      '/query',
      [NostrFilters.searchUsers(text, limit: limit).toJson()],
      timeout: timeout,
      abort: abort,
    );
  }
}
