part of 'activity_provider.dart';

extension _ActivityTransfer on _ActivityBinding {
  bool get canTransfer =>
      sending && !_absent && _fresh && _store!.canSend && settled();

  /// The caller persists the plan and decides when to retry unknown outcomes.
  Future<List<IntentOutcome>> transfer(
    List<ReadIntent> intents, {
    bool refresh = true,
  }) async {
    if (!_posting && canTransfer) {
      _posting = true;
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
        _posting = false;
      }
    }
    return List.filled(intents.length, IntentOutcome.unknown);
  }

  void mark(
    Ref ref,
    ActivityMuteEdits edits,
    List<ReadIntent> marks, {
    required bool automatic,
  }) {
    // Discovery can still be in flight before the store loads its flags.
    if (_store == null &&
        ref.read(buzzV1ActivityFlagsProvider)(edits.scope).load() == null) {
      return;
    }
    if (automatic) {
      edits.recordAutomaticMarks(marks, pending: _checkingSupport);
    } else {
      edits.recordMarks(marks, pending: _checkingSupport);
    }
  }
}
