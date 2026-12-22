part of '../channels_page.dart';

/// Says when unread status is not syncing with other devices: retries on tap
/// while connected, says it resumes on reconnect while offline, or, once the
/// relay refused read state for the session, says how to recover.
class _ReadStateSyncNotice extends ConsumerWidget {
  const _ReadStateSyncNotice();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final (:failed, :unsupported) = ref.watch(
      readStateProvider.select(
        (state) =>
            (failed: state.syncFailed, unsupported: state.syncUnsupported),
      ),
    );
    final online = ref.watch(
      relaySessionProvider.select(
        (session) => session.status == SessionStatus.connected,
      ),
    );
    // Unsupported outlasts unrelated successes: marks stay unsendable until
    // a new session, so it does not depend on the current error.
    if (!failed && !unsupported) return const SizedBox.shrink();
    final text = Text(
      unsupported
          ? 'Unread status can’t sync with your other devices right now. Sign in again or restart Buzz to try again.'
          : online
          ? 'Unread status isn’t syncing with your other devices. Tap to retry.'
          // Reconnecting resyncs read state on its own.
          : 'Unread status isn’t syncing with your other devices. It will retry when you’re back online.',
      style: context.textTheme.bodySmall?.copyWith(
        color: context.colors.onSurfaceVariant,
      ),
    );
    if (unsupported || !online) {
      return Padding(
        key: const Key('read-state-sync-notice'),
        padding: const EdgeInsets.fromLTRB(
          Grid.gutter,
          Grid.xs,
          Grid.gutter,
          0,
        ),
        child: Padding(padding: const EdgeInsets.all(Grid.xs), child: text),
      );
    }
    return Padding(
      padding: const EdgeInsets.fromLTRB(Grid.gutter, Grid.xs, Grid.gutter, 0),
      child: Semantics(
        button: true,
        child: InkWell(
          key: const Key('read-state-sync-notice'),
          borderRadius: BorderRadius.circular(Radii.lg),
          onTap: () =>
              unawaited(ref.read(readStateProvider.notifier).retrySync()),
          child: Padding(padding: const EdgeInsets.all(Grid.xs), child: text),
        ),
      ),
    );
  }
}
