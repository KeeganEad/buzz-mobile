part of '../compose_bar.dart';

_DraftAttachments _useDraftAttachments(
  WidgetRef ref,
  String key,
  String identity,
  ValueNotifier<int> preparing,
  ValueNotifier<String?> error, {
  required bool queuedEdit,
}) {
  final items = useMemoized(
    () => _DraftAttachments(
      ref.read(draftFilesProvider),
      ref.read(composeDraftsProvider.notifier),
      preparing,
      error,
      queuedEdit,
      ref.context,
      key,
    ),
    [key, identity],
  );
  useEffect(() => items.dispose, [items]);
  return useListenable(items);
}

/// One editor lifetime. Only the draft store can delete durable files. The
/// store owns pending sources too, so a copy can outlive the editor.
class _DraftAttachments extends ValueNotifier<List<_PendingAttachment>> {
  _DraftAttachments(
    this.files,
    this.drafts,
    this.preparing,
    this.error,
    this.queuedEdit,
    this.context,
    this.key,
  ) : scope = drafts.scope,
      super(const []);

  final DraftFiles files;
  final ComposeDraftsNotifier drafts;
  final String scope;
  final ValueNotifier<int> preparing;
  final ValueNotifier<String?> error;
  final bool queuedEdit;
  bool editLocked = false;
  VoidCallback? guardedRemoval(VoidCallback? remove) => remove == null
      ? null
      : () {
          if (!current || editLocked || preparing.value != 0 || hasMedia) {
            return;
          }
          editLocked = true;
          remove();
        };
  final BuildContext context;
  final String key;
  bool active = true;
  bool updating = false;
  bool get current => active && scope == drafts.scope;
  // A photo-only draft is occupied even while its file is opening. Don't
  // insert a suggested recipient or start a recording in that interval.
  bool get hasMedia => saved.isNotEmpty || value.isNotEmpty;
  bool get hasVoiceNote =>
      saved.any((item) => item.kind == DraftAttachmentKind.voiceNote) ||
      value.any((item) => item.kind == DraftAttachmentKind.voiceNote);

  bool capturing = false;
  bool reserveCamera(_ComposerVoiceNote voiceNote, bool Function() open) {
    if (!current ||
        _rejectsNonVoiceAttachment(voiceNote, this, error) ||
        !accepts(1)) {
      return false;
    }
    drafts.reserveCamera(this, key, () => current && (capturing || open()));
    return true;
  }

  Future<void> capture(
    XFile image,
    bool Function(List<XFile>, {bool deleteAfterUse}) queue,
  ) async {
    capturing = true;
    try {
      final retained = await retainImages([image]);
      drafts.releaseCamera(this);
      if (!current || !queue(retained, deleteAfterUse: true)) {
        await _deleteXFile(retained.single);
      }
    } finally {
      capturing = false;
      drafts.releaseCamera(this);
    }
  }

  bool accepts(int count, {bool replace = false}) {
    if (editLocked) return false;
    if (drafts.cameraOpen(key)) {
      error.value = 'Finish taking the photo first.';
      return false;
    }
    final used = replace ? 0 : math.max(value.length, saved.length);
    if (used + count > 32 ||
        (!queuedEdit && !hasMedia && !drafts.hasAttachmentSlot)) {
      error.value = 'Attachment limit reached. Send or discard a draft first.';
      return false;
    }
    return true;
  }

  Future<List<XFile>> retainImages(List<XFile> images) async {
    final retained = await retainTemporaryImages(images);
    if (queuedEdit) return retained;
    return Future.wait([for (final file in retained) files.adopt(scope, file)]);
  }

  static const missingFile =
      'Attachment unavailable. Remove it or reopen to retry.';
  bool get unavailable =>
      value.any((item) => item.localFile == null && item.gif == null);
  Future<void> _tail = Future.value();
  int _generation = 0;
  bool _restoring = false;
  bool _stagedHere = false;

  // An initial thread route briefly builds the parent composer. Loading its
  // existing draft is safe to interrupt. Picking or staging new media isn't.
  bool get holdsWork =>
      preparing.value > (_restoring ? 1 : 0) ||
      (_stagedHere && value.isNotEmpty);

  List<DraftAttachment> saved = const [];
  VoidCallback? cancel;

  @override
  void dispose() {
    active = false;
    drafts.releaseCamera(this);
    if (_restoring && context.mounted && preparing.value > 0) _cancelRestore();
    unawaited(_deleteOwnedAttachments(value));
    super.dispose();
  }

  void _cancelRestore() {
    _generation++;
    if (_restoring) {
      _restoring = false;
      preparing.value--;
    }
    _tail = Future.value();
  }

  Future<void> get ready => _tail;

  void add(List<_PendingAttachment> batch) {
    if (!current) {
      unawaited(_deleteOwnedAttachments(batch));
      return;
    }
    if (!accepts(batch.length)) {
      unawaited(_deleteOwnedAttachments(batch));
      return;
    }
    _stagedHere = true;
    if (queuedEdit) {
      value = [...value, ...batch];
      return;
    }
    final staged = <_PendingAttachment>[];
    for (final item in batch) {
      if (item.gif case final gif?) {
        staged.add(
          _PendingAttachment.gif(
            gif,
            saved: DraftAttachment(
              kind: DraftAttachmentKind.gif,
              name: gif.title,
              url: gif.url,
              preview: gif.preview,
            ),
          ),
        );
        continue;
      }
      final leaf = files.adoptedLeaf(item.file);
      final record = DraftAttachment(
        id: const Uuid().v4(),
        kind: item.kind,
        name: item.file.name,
        leaf: leaf,
        reservedLeaf: item.deleteAfterUse ? null : files.newLeaf(item.file),
        temporary: leaf == null ? item.file : null,
        ownsTemporary: leaf == null && item.deleteAfterUse,
        mime: item.file.mimeType,
        duration: item.duration,
        waveform: item.waveform,
      );
      staged.add(_fromFile(record, item.file));
    }
    // Publish the complete batch before any await. Neither preview nor Send
    // depends on the private copy or its preferences write.
    if (_restoring) {
      // The visible strip is empty until open finishes. Extend the stored
      // list so a pick made in that interval cannot replace the earlier files.
      final draft = drafts.draftFor(key)!;
      drafts.save(
        key: key,
        channelId: draft.channelId,
        threadHeadId: draft.threadHeadId,
        text: draft.text,
        mentions: draft.mentions,
        mentionsInvalid: draft.mentionsInvalid,
        attachments: [...saved, for (final item in staged) item.saved!],
      );
    } else {
      value = [...value, ...staged];
    }
    for (final pending in staged) {
      final item = pending.saved!;
      if (item.temporary == null) continue;
      unawaited(
        drafts.retain(item).then((ok) {
          if (!ok && current && saved.any((a) => a.id == item.id)) {
            error.value = 'Couldn’t save attachments. Send before leaving.';
          }
        }),
      );
    }
  }

  static _PendingAttachment _fromFile(DraftAttachment item, XFile? file) =>
      _PendingAttachment(
        file: file,
        saved: item,
        kind: item.kind,
        duration: item.duration,
        waveform: item.waveform,
      );

  Future<List<_PendingAttachment>> load(List<DraftAttachment> records) async {
    final items = <_PendingAttachment>[];
    for (final item in records) {
      if (item.kind == DraftAttachmentKind.gif) {
        items.add(
          _PendingAttachment.gif(
            ComposerGif(
              item.url!,
              item.preview!,
              () async {},
              title: item.name,
            ),
            saved: item,
          ),
        );
      } else {
        XFile? file;
        try {
          file = await files.open(scope, item);
        } catch (_) {
          // Keep a removable row and refuse to send an incomplete message.
        }
        items.add(_fromFile(item, file));
      }
    }
    return items;
  }

  bool sameMedia(List<DraftAttachment> records) =>
      records.length == saved.length &&
      records.indexed.every((pair) {
        final (i, item) = pair;
        return item == saved[i] || (item.id != null && item.id == saved[i].id);
      });

  void replaceAll() {
    _cancelRestore();
    final removed = value;
    value = [];
    unawaited(_deleteOwnedAttachments(removed));
  }

  void restore(List<DraftAttachment> records) {
    if (listEquals(records, saved)) return;
    _cancelRestore();
    final ticket = _generation;
    final same = sameMedia(records);
    if (!same) _stagedHere = false;
    saved = records;
    void replace(List<_PendingAttachment> items) {
      if (!current || ticket != _generation) return;
      updating = true;
      value = items;
      updating = false;
      if (unavailable) error.value = missingFile;
    }

    // A background copy finished. Switch upload paths without reopening other
    // files, interrupting a send, or replacing a GIF's share callback.
    if (same &&
        value.length == records.length &&
        records.indexed.every(
          (e) => e.$2 == value[e.$1].saved || e.$2.copyFile != null,
        )) {
      replace([
        for (final (i, item) in records.indexed)
          if (item == value[i].saved) value[i] else value[i].copied(item),
      ]);
      return;
    }
    replace(const []);
    if (records.isEmpty) return;
    _restoring = true;
    preparing.value++;
    _tail = load(records).then(replace).whenComplete(() {
      if (ticket != _generation || !current || !context.mounted) return;
      _restoring = false;
      preparing.value--;
    });
  }

  Future<bool> Function(bool)? beginUpload(
    VoidCallback clear,
    String? soloDestination,
    List<String>? toolbar,
  ) {
    if (queuedEdit) return null;
    updating = true;
    try {
      clear();
      saved = const [];
      return drafts.beginUpload(
        key,
        soloDestination: soloDestination,
        soloToolbar: toolbar,
      );
    } finally {
      updating = false;
    }
  }

  void cancelUpload(
    UploadCancellationToken? token,
    ObjectRef<int> generation,
    ValueNotifier<int> count,
    ValueNotifier<double> progress,
  ) {
    token?.cancel();
    cancel?.call();
    generation.value++;
    count.value = 0;
    progress.value = 0;
  }

  void restoreAfterFailure(List<_PendingAttachment> items) {
    updating = true;
    saved = [for (final item in items) ?item.saved];
    value = items;
    updating = false;
  }
}

Future<void> _finishAttachmentUpload(
  Future<bool> Function(bool)? finish,
  bool sent,
  ScaffoldMessengerState? messenger,
) async {
  if (finish == null ||
      await finish(sent) ||
      !sent ||
      messenger?.mounted != true) {
    return;
  }
  messenger!.showFeedbackSnackBar(
    const SnackBar(
      content: Text(
        'Sent, but the draft may reappear. Check the conversation before resending.',
      ),
    ),
    kind: ToastKind.error,
  );
}
