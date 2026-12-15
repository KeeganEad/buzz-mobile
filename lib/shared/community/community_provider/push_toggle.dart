part of '../community_provider.dart';

/// The same guard crosses every async boundary, including queued storage work.
/// Already-issued platform writes cannot be cancelled, but their completion
/// cannot authorize another write, publication, or UI update after expiry.
class _PushToggleAttempt {
  final deadline = DateTime.now().add(pushOptOutTimeout);
  bool _cancelled = false;

  void cancel() => _cancelled = true;

  void check() {
    if (_cancelled) throw StateError('The push opt-out attempt expired.');
    _checkDeadline(deadline);
  }
}
