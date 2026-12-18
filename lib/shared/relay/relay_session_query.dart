part of 'relay_session.dart';

extension _SessionQuery on RelaySessionNotifier {
  /// POSTs [payload] as JSON to relay [path] with NIP-98 auth and decodes
  /// the event array it answers.
  Future<List<NostrEvent>> _postForEvents(
    String path,
    Object payload, {
    bool Function()? canSend,
    Future<void>? cancel,
    required Duration timeout,
  }) async {
    if (_disposed || _ageRestricted) {
      throw StateError('Relay session is unavailable');
    }
    final generation = _contextGeneration;
    final config = _snapshotConfig;
    final url = Uri.parse(config.baseUrl).resolve(path).toString();
    final bodyBytes = utf8.encode(jsonEncode(payload));
    // Reuse the session transport on success. A timeout rotates immediately
    // for new queries, then closes the retired client after its peers finish.
    // Up to four grant queries can overlap. Cap each before buffering and
    // again during gzip expansion, including non-success responses.
    // Leave room for a single busy channel (600 8 KiB posts take
    // about 5 MiB as JSON). The grant reduces batches on overflow.
    final maxBytes = canSend == null ? null : 8 * 1024 * 1024;
    final response = await _httpQueryClient.post(
      Uri.parse(url),
      headers: {
        'Authorization': buildNip98AuthHeader(
          method: 'POST',
          url: url,
          bodyBytes: bodyBytes,
          nsec: config.nsec,
          pubkey: _queryPubkey,
        ),
        'Content-Type': 'application/json',
      },
      body: bodyBytes,
      timeout: timeout,
      cancel: cancel,
      maxBytes: maxBytes,
      decorate: (client, active) => HostedRelayHttpClient(
        _snapshotAuth,
        config,
        inner: client,
        refreshOnly: canSend != null,
        canSend: () =>
            active() &&
            !_disposed &&
            generation == _contextGeneration &&
            (canSend?.call() ?? true),
      ),
    );
    bool retired() =>
        _disposed ||
        _ageRestricted ||
        generation != _contextGeneration ||
        canSend?.call() == false;
    if (retired()) {
      throw StateError('Relay query belongs to a retired session');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final body = relayResponseText(
        response.bodyBytes,
        response.headers['content-type'],
        maxInflatedBytes: maxBytes,
      );
      if (canSend == null) _activateRateLimitGateFromHttpError(body);
      throw RelayQueryException(response.statusCode, body);
    }
    // Decoding runs off the UI isolate, so the session can retire meanwhile.
    // A retired session reports that, not whatever its bytes decoded to.
    final List<NostrEvent> events;
    try {
      events =
          await (_queryDecoder?.call(response) ??
              decodeRelayQueryResponse(response, maxInflatedBytes: maxBytes));
    } catch (error, stackTrace) {
      if (retired()) {
        throw StateError('Relay query belongs to a retired session');
      }
      _diagnostics.reportError(
        error,
        stackTrace,
        operation: DiagnosticOperation.relayQuery,
      );
      rethrow;
    }
    if (retired()) {
      throw StateError('Relay query belongs to a retired session');
    }
    return events;
  }
}
