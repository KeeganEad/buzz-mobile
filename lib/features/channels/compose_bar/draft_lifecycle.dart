part of '../compose_bar.dart';

bool _shouldQueueText(WidgetRef ref, String draftKey, String text) {
  if (ref.read(relaySessionProvider).status != SessionStatus.connected) {
    return true;
  }
  // A restart can show an offline draft before the outbox releases its claim.
  // Resubmitting it must reuse the saved ID even if the relay is now connected.
  final draft = ref.read(composeDraftsProvider.notifier).draftFor(draftKey);
  return draft?.outboxId != null && draft?.text == text;
}

/// Claims the open draft for the outbox, and says whether a send of its
/// text must be queued rather than published now.
typedef _ComposerOutbox = ({
  Future<String?> Function(String text, String prefix) claim,
  bool Function(String text) shouldQueue,
  Future<bool?> Function() hasRow,
  Future<bool> Function(List<String>) behindRecovery,
  VoidCallback Function() cleanup,
});

// Uploads cannot join the text outbox. Check before taking ownership of
// any files so the original draft (including GIFs) remains retryable.
Future<bool> _canUploadAfterRecovery(
  BuildContext context,
  _ComposerOutbox outbox,
  List<String> keys,
) async {
  var message =
      'An earlier message is waiting to send. Try again after it sends.';
  try {
    if (!await outbox.behindRecovery(keys)) return true;
  } catch (_) {
    message = 'Couldn’t check earlier messages. Try again.';
  }
  if (context.mounted) showBuzzToast(context, message);
  return false;
}

Future<void> _sendTextOnlyDraft({
  required BuildContext context,
  required _MarkdownEditingController controller,
  required ObjectRef<int> draftRevision,
  required int submittedDraftRevision,
  required String submittedText,
  required VoidCallback cleanupStoredDraft,
  required FocusNode focusNode,
  required VoidCallback clearComposer,
  required Future<void> Function() addMentionedNonMembers,
  required _ComposeDraftPayload payload,
  required _OutgoingMentions outgoing,
  required ComposeBarOnSend onSend,
  required ComposeBarOnQueueText? onQueueText,
  required _ComposerOutbox outbox,
  required bool soloFollowUps,
  required ScaffoldMessengerState? messenger,
}) async {
  TextEditingValue? clearedDraftText;
  List<_ComposerMention>? clearedDraftMentions;
  var clearedDraftMentionsInvalid = false;
  int? clearedDraftRevision;

  bool draftChanged() =>
      draftRevision.value != submittedDraftRevision ||
      (onQueueText != null && controller.text != submittedText);

  void restoreClearedDraft() {
    final text = clearedDraftText;
    final mentions = clearedDraftMentions;
    if (!context.mounted ||
        text == null ||
        mentions == null ||
        clearedDraftRevision == null ||
        draftRevision.value != clearedDraftRevision) {
      return;
    }
    controller.replaceDraft(
      text,
      mentions: mentions,
      mentionsInvalid: clearedDraftMentionsInvalid,
    );
    focusNode.requestFocus();
  }

  var cleanup = cleanupStoredDraft;
  Future<String> reserve(String prefix) async {
    if (!context.mounted || draftChanged()) throw StateError('Draft changed.');
    final id = await outbox.claim(submittedText, prefix);
    if (!context.mounted || draftChanged() || id == null) {
      throw StateError('Couldn’t save the draft to this device.');
    }
    cleanup = outbox.cleanup();
    return id;
  }

  try {
    await addMentionedNonMembers();
    if (onQueueText != null && !context.mounted) return;
    // A draft that changed while adding ran is not the draft the user sent.
    // Keep it and send nothing.
    if (context.mounted && draftChanged()) {
      messenger?.showFeedbackSnackBar(
        const SnackBar(content: Text('Not sent. Message changed.')),
        kind: ToastKind.error,
      );
      return;
    }
    final tags = [...payload.mediaTags, ...outgoing.referenceTags];
    final behindRecovery =
        onQueueText != null &&
        soloFollowUps &&
        await outbox.behindRecovery(outgoing.pubkeys);
    if (onQueueText != null && (!context.mounted || draftChanged())) {
      if (context.mounted) showBuzzToast(context, 'Not sent. Message changed.');
      return;
    }
    if (onQueueText != null &&
        (behindRecovery || outbox.shouldQueue(submittedText))) {
      var committed = false;
      String? claimed;
      Future<void> enqueue() async {
        if (!context.mounted || draftChanged()) return;
        final id = claimed ?? await outbox.claim(submittedText, '');
        if (!context.mounted || draftChanged()) {
          return;
        }
        if (id == null) {
          throw StateError('Couldn’t save the draft to this device.');
        }
        await onQueueText(
          id,
          submittedText,
          payload.content,
          outgoing.pubkeys,
          tags,
        );
        committed = true;
      }

      // The claim can survive an interrupted insertion. Only a durable row
      // already owns this send and can bypass Solo ordering on retry.
      // Null means a fresh draft, false a claim without a durable outbox row.
      final hasRow = soloFollowUps ? await outbox.hasRow() : true;
      if (hasRow != true) {
        if (!context.mounted || draftChanged()) return;
        // Give both stores the same identity before either can commit.
        claimed = await reserve('plain-');
        if (!context.mounted || draftChanged()) return;
        await ComposerSendOrigin.withOfflineOutbox(
          claimed,
          enqueue,
          () {
            committed = true;
            cleanup();
          },
          () => onSend(payload.content, outgoing.pubkeys, mediaTags: tags),
          retry: hasRow == false,
          behindRecovery: behindRecovery,
          reserve: (prefix) async {
            final id = await reserve(prefix);
            claimed = id;
            return id;
          },
        );
      } else {
        await enqueue();
      }
      if (committed && context.mounted && !draftChanged()) {
        clearComposer();
      }
      return;
    }
    void clearSubmittedDraft() {
      if (!context.mounted || draftChanged()) return;
      clearedDraftText = controller.value;
      clearedDraftMentions = controller.bindings;
      clearedDraftMentionsInvalid = controller.mentionsInvalid;
      clearComposer();
      clearedDraftRevision = draftRevision.value;
    }

    Future<void> queueAfterConnectionLoss(NostrEvent? possiblySent) =>
        onQueueText!(
          const Uuid().v4(),
          submittedText,
          payload.content,
          outgoing.pubkeys,
          tags,
          possiblySent: possiblySent,
        );

    await ComposerSendOrigin.uponLocalInsertion(
      clearSubmittedDraft,
      () async {
        try {
          await onSend(payload.content, outgoing.pubkeys, mediaTags: tags);
        } on RelayNotConnectedError {
          // A destination can also lose connectivity during send preparation,
          // before it reaches the signed publish and its own fallback.
          if (onQueueText == null) rethrow;
          await queueAfterConnectionLoss(null);
        }
      },
      reserve: soloFollowUps ? reserve : null,
      connectionFallback: onQueueText == null ? null : queueAfterConnectionLoss,
    );
    // A send destination without an optimistic timeline clears on success.
    if (clearedDraftRevision == null) {
      clearSubmittedDraft();
      if (clearedDraftRevision == null) cleanup();
    }
  } on ActiveCommunityChangedError {
    restoreClearedDraft();
    _reportSendCancelledByCommunitySwitch(messenger);
  } catch (error) {
    // The caller runs unawaited, so surface publish failures and restore the
    // sent draft unless the user has already started a new one.
    restoreClearedDraft();
    messenger?.showFeedbackSnackBar(
      SnackBar(content: Text(_sendFailureMessage(error))),
      kind: ToastKind.error,
    );
  }
}

_ComposerOutbox _useComposeDraftLifecycle({
  required ObjectRef<ComposerAudience?> audienceRef,
  required String? queuedEditText,
  required List<dynamic> queuedBindings,
  required ValueChanged<List<Map<String, dynamic>>>? onQueuedBindingsChanged,
  required QueueEditChanged? onQueuedEditChanged,
  required FocusNode focusNode,
  required BuildContext context,
  required ObjectRef<_ComposerVoiceNote> voiceNote,
  required WidgetRef ref,
  required _MarkdownEditingController controller,
  required String draftKey,
  required String channelId,
  required String? threadHeadId,
  required String draftIdentity,
  required ObjectRef<int> draftRevision,
  required ObjectRef<String?> prefillText,
  required _DraftAttachments attachments,
  required ObjectRef<int> uploadGeneration,
  required ObjectRef<UploadCancellationToken?> activeUploadCancellation,
  required ValueNotifier<int> uploadingCount,
  required ValueNotifier<bool> isSending,
  required ValueNotifier<_AttachmentSurface> attachmentSurface,
  required ValueNotifier<String?> uploadError,
  required _IOSAttachmentPopoverController iosAttachmentPopover,
  required VoidCallback onDraftIdentityChanged,
}) {
  _useQueuedEdit(
    context,
    controller,
    focusNode,
    queuedEditText,
    queuedBindings,
    onQueuedBindingsChanged,
    onQueuedEditChanged,
  );
  final editingQueuedMessage = queuedEditText != null;
  // Retire the old listener before restoring another scope's text: replacement
  // effects can run before the previous effect's cleanup.
  final owner = useMemoized(Object.new, [draftKey, draftIdentity]);
  final currentOwner = useRef(owner)..value = owner;
  final lastDraftIdentity = useRef<String?>(null);
  final claimOutboxSend = useRef<Future<String?> Function(String, String)>(
    (_, _) async => null,
  );
  useEffect(() {
    if (editingQueuedMessage) {
      void changed() => draftRevision.value++;
      controller.addListener(changed);
      return () => controller.removeListener(changed);
    }
    final identity = '$draftIdentity\u0000$draftKey';
    final shouldHydrate = lastDraftIdentity.value != identity;
    final identityChanged =
        lastDraftIdentity.value != null && lastDraftIdentity.value != identity;
    lastDraftIdentity.value = identity;
    final saved = ref.read(composeDraftsProvider.notifier).draftFor(draftKey);
    // Text and bindings restore from one persisted snapshot, together.
    final restored = controller.restoredMentions(saved);
    void hydrate(String text) => controller.replaceDraft(
      TextEditingValue(text: text),
      mentions: restored,
      mentionsInvalid: saved?.mentionsInvalid ?? false,
    );
    if (identityChanged) {
      prefillText.value = null;
      draftRevision.value += 1;
      onDraftIdentityChanged();
      uploadGeneration.value += 1;
      activeUploadCancellation.value?.cancel();
      activeUploadCancellation.value = null;
      uploadingCount.value = 0;
      isSending.value = false;
      attachmentSurface.value = _AttachmentSurface.closed;
      uploadError.value = null;
      unawaited(iosAttachmentPopover.dispose());

      hydrate(saved?.text ?? '');
    } else if (saved != null && controller.text.isEmpty) {
      hydrate(saved.text);
    } else if (shouldHydrate && saved == null) {
      controller.replaceDraft(controller.value, mentions: const []);
    }

    if (shouldHydrate) attachments.restore(saved?.attachments ?? const []);
    var lastPersistedText = controller.text;
    var lastBindings = [for (final m in controller.bindings) m.toDraft()];
    var lastInvalid = controller.mentionsInvalid;
    void persistDraft({bool claiming = false, bool mediaChanged = false}) {
      if (!identical(currentOwner.value, owner) || !attachments.current) return;
      final text = controller.text;
      // A suggestion becomes a draft when edited or explicitly queued.
      if (!claiming && !mediaChanged && text == prefillText.value) return;
      // The editor already carried the bindings across the edit, so text and
      // bindings are one snapshot here.
      final bindings = [for (final m in controller.bindings) m.toDraft()];
      final invalid = controller.mentionsInvalid;
      if (!claiming &&
          !mediaChanged &&
          text == lastPersistedText &&
          invalid == lastInvalid &&
          listEquals(bindings, lastBindings)) {
        return;
      }
      lastBindings = bindings;
      lastInvalid = invalid;
      lastPersistedText = text;
      if (attachments.updating) return;
      if (!claiming) draftRevision.value += 1;
      ref
          .read(composeDraftsProvider.notifier)
          .save(
            key: draftKey,
            channelId: channelId,
            threadHeadId: threadHeadId,
            text: text,
            attachments: attachments.saved,
            soloToolbar: audienceRef.value?.loading == true
                ? null
                : audienceRef.value?.toolbar,
            mentions: bindings,
            mentionsInvalid: invalid,
            transcriptionId: voiceNote.value.insertedTranscriptionId.value,
          );
    }

    claimOutboxSend.value = (text, prefix) async {
      if (!identical(currentOwner.value, owner) || controller.text != text) {
        return null;
      }
      if (text == prefillText.value) persistDraft(claiming: true);
      return ref
          .read(composeDraftsProvider.notifier)
          .claimOutboxSend(draftKey, text, prefix: prefix);
    };
    void mediaChanged() {
      if (attachments.updating || !attachments.current) return;
      if (!attachments.unavailable &&
          uploadError.value == _DraftAttachments.missingFile) {
        uploadError.value = null;
      }
      attachments.saved = [for (final item in attachments.value) ?item.saved];
      persistDraft(mediaChanged: true);
      unawaited(
        attachments.drafts.pendingWrite.then((ok) {
          if (!ok && attachments.current) {
            uploadError.value = 'Couldn’t save the draft. Send before leaving.';
          }
        }),
      );
    }

    attachments.addListener(mediaChanged);
    controller.addListener(persistDraft);
    // Another writer, such as a failed quick send from Siri, can save this
    // draft while the composer is open; show its text rather than overwrite
    // it with the next keystroke. Own saves match lastPersistedText.
    final external = ref.listenManual(
      composeDraftsProvider.select(
        (drafts) => drafts.where((d) => d.key == draftKey).firstOrNull,
      ),
      (previous, saved) {
        if (!identical(currentOwner.value, owner) || !attachments.current) {
          return;
        }
        if (attachments.updating) return;
        final media = saved?.attachments ?? const <DraftAttachment>[];
        if (!attachments.sameMedia(media)) draftRevision.value++;
        attachments.restore(media);
        // A queued send owns this exact draft after a restart. The runner can
        // remove it while the editor is already showing the recovered text.
        if (saved == null &&
            (previous?.outboxId != null ||
                previous?.attachments.isNotEmpty == true) &&
            controller.text == previous?.text) {
          lastPersistedText = '';
          lastBindings = const [];
          lastInvalid = false;
          draftRevision.value += 1;
          controller.replaceDraft(TextEditingValue.empty, mentions: const []);
          return;
        }
        if (saved == null ||
            ((saved.text == lastPersistedText ||
                    saved.text == controller.text) &&
                saved.mentionsInvalid == lastInvalid &&
                listEquals(saved.mentions, lastBindings))) {
          return;
        }
        // A newer draft: an ordinary send that fails must not restore over it.
        // Text and the keys its mentions are bound to change together.
        draftRevision.value += 1;
        lastPersistedText = saved.text;
        lastBindings = List.of(saved.mentions);
        lastInvalid = saved.mentionsInvalid;
        controller.replaceDraft(
          TextEditingValue(text: saved.text),
          mentions: controller.restoredMentions(saved),
          mentionsInvalid: saved.mentionsInvalid,
        );
      },
    );
    return () {
      attachments.removeListener(mediaChanged);
      controller.removeListener(persistDraft);
      external.close();
    };
  }, [controller, draftKey, draftIdentity, onDraftIdentityChanged]);
  _useComposerShareDelivery(
    context: context,
    ref: ref,
    draftKey: draftKey,
    controller: controller,
    attachments: attachments,
    draftRevision: draftRevision,
    voiceNote: voiceNote,
    uploadError: uploadError,
  );
  return (
    cleanup: () => attachments.drafts.cleanupAfterSend(draftKey),
    claim: (text, prefix) => claimOutboxSend.value(text, prefix),
    behindRecovery: (keys) async {
      var scope = ref.read(textOutboxScopeProvider);
      if (scope == null) {
        final active = ref.read(activeCommunityProvider);
        final previous = active.value;
        final signer = ref.read(myPubkeyProvider);
        if (!active.isLoading || previous == null || signer == null) {
          throw StateError('Outbox unavailable.');
        }
        final next = await ref.read(activeCommunityProvider.future);
        if (!context.mounted ||
            next?.id != previous.id ||
            next?.nsec != previous.nsec ||
            next?.relayUrl != previous.relayUrl) {
          throw ActiveCommunityChangedError('Community changed.');
        }
        scope = ref.read(textOutboxScopeProvider);
        if (scope == null ||
            scope.communityId != previous.id ||
            scope.pubkey != signer) {
          throw ActiveCommunityChangedError('Community changed.');
        }
      }
      final store = ref.read(textOutboxStoreProvider);
      final immediate =
          !ref.read(followUpBehavior) &&
          ref.read(relaySessionProvider).status == SessionStatus.connected &&
          ref
                  .read(composeDraftsProvider.notifier)
                  .draftFor(draftKey)
                  ?.outboxId ==
              null;
      try {
        final result = await store.hasOrderedSend(scope, channelId, keys);
        if (!context.mounted || ref.read(textOutboxScopeProvider) != scope) {
          throw ActiveCommunityChangedError('Community changed.');
        }
        return result;
      } on ActiveCommunityChangedError {
        rethrow;
      } catch (_) {
        if (immediate &&
            context.mounted &&
            ref.read(textOutboxScopeProvider) == scope) {
          return false;
        }
        rethrow;
      }
    },
    hasRow: () async {
      final id = ref
          .read(composeDraftsProvider.notifier)
          .draftFor(draftKey)
          ?.outboxId;
      if (id == null) return null;
      final scope = ref.read(textOutboxScopeProvider);
      if (scope == null) throw StateError('Outbox unavailable.');
      final rows = await ref.read(textOutboxStoreProvider).list(scope);
      return rows.any((row) => row.id == id);
    },
    shouldQueue: (text) => _shouldQueueText(ref, draftKey, text),
  );
}

// Report aggregate work independently of rebuilds, including sub-frame failures.
void _useComposerBusy({
  required ValueNotifier<bool> isSending,
  required ValueNotifier<int> uploadingCount,
  required ValueNotifier<int> preparingAttachments,
  required bool isDraft,
  required ValueChanged<bool>? onChanged,
}) {
  final busyCallback = useRef(onChanged);
  busyCallback.value = onChanged;
  useEffect(() {
    var active = true;
    void reportCurrent() {
      if (!active) return;
      busyCallback.value?.call(
        isSending.value ||
            uploadingCount.value > 0 ||
            (isDraft && preparingAttachments.value > 0),
      );
    }

    void reportBusy() {
      // Scope changes can reset the composer from a build-time effect.
      // Ordinary operation completions still release the parent immediately.
      if (SchedulerBinding.instance.schedulerPhase ==
          SchedulerPhase.persistentCallbacks) {
        WidgetsBinding.instance.addPostFrameCallback((_) => reportCurrent());
      } else {
        reportCurrent();
      }
    }

    final sources = [isSending, uploadingCount, preparingAttachments];
    for (final source in sources) {
      source.addListener(reportBusy);
    }
    return () {
      active = false;
      for (final source in sources) {
        source.removeListener(reportBusy);
      }
      // Disposal can happen during a parent build. Release after that frame.
      final callback = busyCallback.value;
      WidgetsBinding.instance.addPostFrameCallback(
        (_) => callback?.call(false),
      );
    };
  }, [isSending, uploadingCount, preparingAttachments, isDraft]);
}

String _composeEditorKey(
  String channelId,
  String? threadHeadId,
  String? queuedEditText,
) {
  final key = composeDraftKey(channelId, threadHeadId: threadHeadId);
  return queuedEditText == null ? key : 'queue-edit:$key';
}

typedef QueueEditChanged =
    void Function(String, TextSelection, TextSelection, List<TextRange>);
void _useQueuedEdit(
  BuildContext context,
  _MarkdownEditingController controller,
  FocusNode focusNode,
  String? queuedEditText,
  List<dynamic> queuedBindings,
  ValueChanged<List<Map<String, dynamic>>>? onQueuedBindingsChanged,
  QueueEditChanged? onQueuedEditChanged,
) {
  useEffect(() {
    final text = queuedEditText;
    if (text != null) {
      controller.replaceDraft(
        TextEditingValue(
          text: text,
          selection: TextSelection.collapsed(offset: text.length),
        ),
        mentions: [
          for (final raw in queuedBindings)
            if (ComposeDraftMention.fromJson(raw, text) case final binding?)
              _ComposerMention.restored(binding, text),
        ],
      );
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) focusNode.requestFocus();
      });
      var previous = controller.selection;
      void recordEdit() {
        final before = previous;
        previous = controller.selection;
        onQueuedBindingsChanged?.call([
          for (final m in controller.bindings) m.toDraft().toJson(),
        ]);
        onQueuedEditChanged?.call(
          controller.text,
          before,
          previous,
          controller.queueCuts,
        );
      }

      controller.addListener(recordEdit);
      return () => controller.removeListener(recordEdit);
    }
    return null;
  }, [controller]);
}

void _useCollapseWhenUnfocused(
  FocusNode focusNode,
  ValueNotifier<bool> isEmojiPickerOpen,
  VoidCallback collapseComposer,
) {
  useEffect(() {
    void collapseWhenUnfocused() {
      if (!focusNode.hasFocus && !isEmojiPickerOpen.value) {
        collapseComposer();
      }
    }

    focusNode.addListener(collapseWhenUnfocused);
    return () => focusNode.removeListener(collapseWhenUnfocused);
  }, [focusNode]);
}

ComposeBarOnSend _withSubmittedDraft(
  ComposeBarOnSend send,
  _OutgoingMentions outgoing,
  Rect? origin,
  String draft,
  List<Map<String, dynamic>> bindings,
  String wireText,
  String? fingerprint,
  _ResolvedMentions resolved,
) =>
    (content, recipients, {mediaTags = const []}) => ComposerSendOrigin.run(
      origin,
      () => ComposerSendOrigin.withDraft(
        draft,
        bindings,
        wireText,
        () => ComposerSendOrigin.withAudience(
          outgoing.implicitAgents,
          () => send(content, recipients, mediaTags: mediaTags),
        ),
        mediaFingerprint: fingerprint,
        // Keep typed spans separate from picked bindings. A queue edit
        // may reopen before the roster can rediscover the original names.
        schedulingRanges: [
          for (final tag in resolved.placed)
            if (recipients.contains(tag.pubkey) &&
                resolved.nameEnds[tag.start] != null)
              <Object>[tag.start, resolved.nameEnds[tag.start]!, tag.pubkey],
        ],
      ),
    );
