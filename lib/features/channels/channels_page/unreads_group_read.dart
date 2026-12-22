part of '../channels_page.dart';

/// Where Unreads would say it is caught up while the reader's group mentions
/// are not known yet: loading while they are read, Retry after a failed read,
/// and that the relay can't be reached while it can't.
class _UnreadsGroupRead extends ConsumerWidget {
  const _UnreadsGroupRead({required this.failed});

  final bool failed;

  @override
  Widget build(BuildContext context, WidgetRef ref) => Padding(
    padding: const EdgeInsets.all(Grid.md),
    child: !failed && ref.watch(groupReadOfflineProvider)
        ? Text(
            groupReadOfflineText,
            textAlign: TextAlign.center,
            style: context.textTheme.bodyMedium?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          )
        : failed
        ? Column(
            children: [
              Text(
                'Couldn’t check for mentions',
                textAlign: TextAlign.center,
                style: context.textTheme.bodyMedium?.copyWith(
                  color: context.colors.onSurfaceVariant,
                ),
              ),
              TextButton(
                onPressed: () => refreshGroupRead(ref),
                child: const Text('Retry'),
              ),
            ],
          )
        : Semantics(
            label: 'Loading',
            child: const Center(
              child: SizedBox.square(
                dimension: Grid.lg,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
          ),
  );
}
