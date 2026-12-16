part of '../compose_bar.dart';

// Retry goes through the same mention, membership, upload and destination
// checks as Send. Never load the failed message into the live text field.
_MarkdownEditingController _retryInput(ComposeDraft draft) {
  final input = _MarkdownEditingController();
  input.replaceDraft(
    TextEditingValue(text: draft.text),
    mentions: input.restoredMentions(draft),
    mentionsInvalid: draft.mentionsInvalid,
  );
  return input;
}

class _FailedSends extends ConsumerWidget {
  const _FailedSends({
    required this.editor,
    required this.retry,
    required this.canEdit,
    required this.audience,
  });
  final String editor;
  final ComposerAudience? audience;
  final bool Function() canEdit;
  final ValueChanged<ComposeDraft>? retry;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final store = ref.read(composeDraftsProvider.notifier);
    final rows = ref
        .watch(
          composeDraftsProvider.select(
            (drafts) => _FailedRows([
              for (final d in drafts)
                if (d.recovered &&
                    d.editorKey == editor &&
                    !store.isUploading(d))
                  d,
            ]),
          ),
        )
        .rows;
    if (rows.isEmpty) return const SizedBox.shrink();
    return Container(
      color: context.colors.surface,
      constraints: BoxConstraints(
        maxHeight: MediaQuery.sizeOf(context).height * .25,
      ),
      child: ListView.builder(
        primary: false,
        shrinkWrap: true,
        itemCount: rows.length,
        itemBuilder: (context, index) {
          final row = rows[index];
          final name = [
            if (row.text.isNotEmpty) row.text,
            for (final item in row.attachments) item.name,
          ].join(' · ');
          return Semantics(
            key: ValueKey(row.key),
            container: true,
            explicitChildNodes: true,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.end,
              children: [
                Text(name, maxLines: 2, overflow: TextOverflow.ellipsis),
                Wrap(
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('Not sent', style: context.textTheme.labelSmall),
                    TextButton(
                      onPressed: retry == null ? null : () => retry!(row),
                      child: Text('Retry', semanticsLabel: 'Retry $name'),
                    ),
                    TextButton(
                      onPressed: () {
                        if (!canEdit() || !store.editFailed(row)) {
                          showBuzzToast(
                            context,
                            'Finish your current draft before editing this message.',
                          );
                        } else if (row.soloToolbar case final keys?) {
                          audience?.onToolbarChanged(keys);
                        }
                      },
                      child: Text('Edit', semanticsLabel: 'Edit $name'),
                    ),
                    TextButton(
                      onPressed: () async {
                        final confirmed = await showDestructiveConfirmation(
                          context: context,
                          title: 'Discard saved send?',
                          message:
                              'This removes this message and its attachments from this device.',
                          confirmLabel: 'Discard',
                        );
                        if (confirmed &&
                            context.mounted &&
                            store.draftFor(row.key) == row) {
                          store.remove(row.key);
                        }
                      },
                      child: Text('Discard', semanticsLabel: 'Discard $name'),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _FailedRows {
  const _FailedRows(this.rows);
  final List<ComposeDraft> rows;
  @override
  bool operator ==(Object other) =>
      other is _FailedRows && listEquals(rows, other.rows);
  @override
  int get hashCode => Object.hashAll(rows);
}

void _membershipError(
  BuildContext context,
  _DraftAttachments attachments,
  Future<void> Function() retry,
) {
  if (!attachments.current) return;
  showBuzzToast(
    context,
    'Not sent. Couldn’t check members.',
    kind: ToastKind.error,
    onRetry: () {
      if (context.mounted && attachments.current) unawaited(retry());
    },
  );
}
