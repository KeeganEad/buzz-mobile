part of 'activity_provider.dart';

extension _ActivityTransfer on _ActivityBinding {
  // The hosted client calls this after obtaining credentials, immediately
  // before handing the request to HTTP.
  bool get canPost =>
      _postingGeneration == _discoveryGeneration &&
      canTransfer &&
      _carry?.allowDispatch() == true;

  bool get canTransfer =>
      sending &&
      !_checkingSupport &&
      !_absent &&
      _fresh &&
      _store!.canSend &&
      settled();

  /// The caller persists the plan and decides when to retry unknown outcomes.
  Future<List<IntentOutcome>> transfer(
    List<ReadIntent> intents, {
    bool refresh = true,
  }) async {
    final carry = _carry;
    if (_postingGeneration == null && canTransfer) {
      _postingGeneration = _discoveryGeneration;
      final store = _store!;
      try {
        final result = await _signals.write(
          intents,
          store,
          _client!.readState,
          () => !_closed && _signalAuthor != null && identical(store, _store),
        );
        if (refresh &&
            !_closed &&
            result.outcomes.contains(IntentOutcome.applied)) {
          unawaited(sync());
        }
        return result.outcomes;
      } on BuzzV1Exception catch (error) {
        if (!_closed) _store!.requestFailed(error);
      } on Object catch (error) {
        debugPrint('Activity transfer failed: ${error.runtimeType}');
      } finally {
        _postingGeneration = null;
      }
    }
    if (!refresh) carry?.transferFailed();
    return List.filled(intents.length, IntentOutcome.unknown);
  }
}
