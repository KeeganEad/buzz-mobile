part of '../compose_bar.dart';

class _ComposeBarLayout extends HookWidget {
  final GlobalKey surfaceKey;
  final VoidCallback? removeEmptyEdit;
  final Widget? voiceNoteRecorder;
  final Animation<double> dictationTurns;

  final VoidCallback? onTextTap;
  final List<_PendingAttachment> attachments;
  final ValueChanged<int> onRemoveAttachment;
  final String? uploadError;
  final bool isExpanded;
  final _MarkdownEditingController controller;
  final FocusNode focusNode;
  final EditableTextContextMenuBuilder contextMenuBuilder;
  final ValueChanged<KeyboardInsertedContent> onContentInserted;
  final VoidCallback onSend;
  final KeyEventResult Function(FocusNode, KeyEvent) onKeyEvent;
  final String resolvedHint;
  final _AttachmentSurface attachmentSurface;
  final ValueChanged<BuildContext> onAttachmentTap;
  final VoidCallback onExpand;
  final Animation<double> expansionAnimation;
  final Duration motionDuration;
  final Duration resizeDuration;
  final VoidCallback onEmoji;
  final VoidCallback onVoiceNote;

  final bool canSend;
  final bool showAttachments;
  final bool hasPendingUploads;
  final bool isSending;
  final bool readOnly;
  final TextStyle textStyle;

  const _ComposeBarLayout({
    required this.dictationTurns,
    required this.surfaceKey,
    this.removeEmptyEdit,
    required this.textStyle,
    required this.voiceNoteRecorder,
    this.onTextTap,
    required this.attachments,
    required this.onRemoveAttachment,
    required this.uploadError,
    required this.isExpanded,
    required this.controller,
    required this.focusNode,
    required this.contextMenuBuilder,
    required this.onContentInserted,
    required this.onSend,
    required this.onKeyEvent,
    required this.resolvedHint,
    required this.attachmentSurface,
    required this.onAttachmentTap,
    required this.onExpand,
    required this.expansionAnimation,
    required this.motionDuration,
    required this.resizeDuration,
    required this.onEmoji,
    required this.onVoiceNote,
    required this.canSend,
    this.showAttachments = true,
    required this.hasPendingUploads,
    required this.isSending,
    this.readOnly = false,
  });

  bool get inlineDictation =>
      defaultTargetPlatform == TargetPlatform.iOS &&
      voiceNoteRecorder is VoiceNoteComposerRecorder &&
      (voiceNoteRecorder! as VoiceNoteComposerRecorder).isDictation;

  @override
  Widget build(BuildContext context) {
    final stripKey = useMemoized(() => GlobalKey(), [
      attachments.firstOrNull?.id,
    ]);
    final compactRecording =
        inlineDictation ||
        (defaultTargetPlatform == TargetPlatform.iOS &&
            voiceNoteRecorder is ComposerTranscribingLabel);
    final recordingTransition = useAnimationController(
      duration: motionDuration,
      reverseDuration: resizeDuration == Duration.zero
          ? Duration.zero
          : const Duration(milliseconds: 140),
      initialValue: voiceNoteRecorder == null || compactRecording ? 0 : 1,
    );
    useEffect(() {
      if (voiceNoteRecorder == null || compactRecording) {
        recordingTransition.reverse();
      } else {
        recordingTransition.forward();
      }
      return null;
    }, [voiceNoteRecorder != null, compactRecording, motionDuration]);
    return _DragDownToDismissKeyboard(
      child: _buildBar(context, recordingTransition, stripKey),
    );
  }

  /// The collapsed composer's text: the hint, or a preview of the saved
  /// draft capped at half the screen. A long draft fades out at the bottom
  /// instead of scrolling, since a nested scroll view here emptied the iOS
  /// accessibility tree. Tapping opens the editor, which scrolls. The box
  /// still caps lines taller than the text, such as wrapped mention chips.
  Widget _buildInactiveText(BuildContext context) {
    final hasDraft = controller.text.isNotEmpty;
    final style = textStyle.copyWith(
      color: hasDraft
          ? context.colors.onSurface
          : context.colors.onSurfaceVariant,
    );
    if (!hasDraft) {
      // The button around this text is already labeled with the hint, so a
      // second copy here would make screen readers say it twice.
      return ExcludeSemantics(
        child: Text(
          resolvedHint,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: style,
        ),
      );
    }
    final line = TextPainter(
      text: TextSpan(
        text: ' ',
        style: DefaultTextStyle.of(context).style.merge(style),
      ),
      textScaler: MediaQuery.textScalerOf(context),
      textDirection: Directionality.of(context),
    );
    final height = MediaQuery.sizeOf(context).height / 2;
    final maxLines = math.max(1, (height / line.preferredLineHeight).floor());
    line.dispose();
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: height),
      child: controller.bindings.isEmpty
          ? Text(
              controller.text,
              maxLines: maxLines,
              overflow: TextOverflow.fade,
              style: style,
            )
          : Text.rich(
              controller.buildTextSpan(
                context: context,
                style: style,
                withComposing: false,
              ),
              maxLines: maxLines,
              overflow: TextOverflow.fade,
            ),
    );
  }

  Widget _buildBar(
    BuildContext context,
    Animation<double> recordingTransition,
    GlobalKey stripKey,
  ) {
    final hasDraft = controller.text.isNotEmpty;
    final hasVoiceNoteAttachment = attachments.any(
      (attachment) => attachment.kind == DraftAttachmentKind.voiceNote,
    );
    final contentKey = ValueKey(
      hasVoiceNoteAttachment
          ? 'composer-voice-note-preview-content'
          : 'composer-standard-content',
    );
    final attachmentStrip = attachments.isEmpty
        ? null
        : _AttachmentStrip(
            key: stripKey,
            attachments: attachments,
            onRemove: onRemoveAttachment,
          );
    final errorLabel = uploadError == null
        ? null
        : Text(
            uploadError!,
            style: messageCaptionTextStyle.copyWith(
              color: context.colors.error,
            ),
          );
    final composerContent = Column(
      key: contentKey,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (!isExpanded) ...[
          if (attachmentStrip != null) ...[
            attachmentStrip,
            const SizedBox(height: Grid.xxs),
          ],
          if (errorLabel != null) ...[
            Align(alignment: Alignment.centerLeft, child: errorLabel),
            const SizedBox(height: Grid.xxs),
          ],
        ],
        // Keep the inactive state outside the focus system.
        if (isExpanded)
          _ComposerEditingContent(
            textStyle: textStyle,
            attachmentStrip: attachmentStrip,
            errorLabel: errorLabel,
            errorText: uploadError,
            editor: _buildTextField(context),
          )
        else
          ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 28),
            child: Row(
              children: [
                Expanded(
                  child: Semantics(
                    button: true,
                    label: resolvedHint,
                    child: GestureDetector(
                      key: const ValueKey('collapsed-composer-input'),
                      behavior: HitTestBehavior.opaque,
                      onTap: () => _runComposerAction(onExpand),
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          vertical: hasDraft ? Grid.half : 0,
                          horizontal: Grid.half,
                        ),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: _buildInactiveText(context),
                        ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
      ],
    );
    final contentMotionDuration = resizeDuration == Duration.zero
        ? Duration.zero
        : const Duration(milliseconds: 140);
    final content = ClipRect(
      child: AnimatedSwitcher(
        key: const ValueKey('composer-content-morph'),
        duration: contentMotionDuration,
        switchInCurve: Curves.easeOutCubic,
        switchOutCurve: Curves.easeOutCubic,
        layoutBuilder: (currentChild, previousChildren) => Stack(
          alignment: Alignment.bottomCenter,
          children: [...previousChildren, ?currentChild],
        ),
        transitionBuilder: (child, animation) => FadeTransition(
          opacity: animation,
          child: SizeTransition(
            sizeFactor: animation,
            alignment: Alignment.bottomCenter,
            child: child,
          ),
        ),
        child: voiceNoteRecorder == null
            ? composerContent
            : KeyedSubtree(
                key: const ValueKey('composer-voice-note-content'),
                child: voiceNoteRecorder!,
              ),
      ),
    );
    return AnimatedBuilder(
      animation: Listenable.merge([expansionAnimation, recordingTransition]),
      child: inlineDictation
          ? ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 32),
              child: Center(child: voiceNoteRecorder!),
            )
          : content,
      builder: (context, child) {
        final progress = expansionAnimation.value.clamp(0.0, 1.0).toDouble();
        final usesCapsule =
            !hasDraft && attachments.isEmpty && uploadError == null;
        final fixedTextCorners =
            attachments.isEmpty &&
            uploadError == null &&
            (voiceNoteRecorder == null || inlineDictation);
        final size = MediaQuery.sizeOf(context);
        final portrait = size.height > size.width;
        // Follow the expansion animation from half the resting row height.
        const portraitInset = 5.0;
        final restingRadius = Radii.container + (portrait ? portraitInset : 0);
        final composerRadius =
            expressiveToolbar &&
                voiceNoteRecorder == null &&
                !hasVoiceNoteAttachment
            ? fixedTextCorners
                  ? Radii.row + (restingRadius - Radii.row) * (1 - progress)
                  : Radii.row
            : fixedTextCorners
            ? Radii.container
            : usesCapsule
            ? Radii.full
            : Radii.dialog + Grid.quarter * (1 - progress);
        final radius = BorderRadius.lerp(
          BorderRadius.circular(composerRadius),
          BorderRadius.circular(Radii.full),
          Curves.easeInOutCubic.transform(recordingTransition.value),
        )!;
        final voiceNoteInsetProgress = hasVoiceNoteAttachment
            ? 1.0
            : recordingTransition.value;
        final landscapeVoiceNote =
            hasVoiceNoteAttachment && size.width > size.height;
        final showControls =
            voiceNoteRecorder == null && recordingTransition.value <= 0.001;
        // Give the resting portrait row 54dp. Yield the extra padding as
        // the controls stack or recording takes over the composer.
        final extraInset = expressiveToolbar && portrait
            ? portraitInset * (1 - progress) * (1 - voiceNoteInsetProgress)
            : 0.0;
        final composer = KeyedSubtree(
          key: surfaceKey,
          child: Container(
            key: const ValueKey('composer-surface'),
            decoration: BoxDecoration(
              // iOS paints this through its glass; Android paints it here.
              color:
                  expressiveToolbar ||
                      defaultTargetPlatform == TargetPlatform.iOS
                  ? Colors.transparent
                  : context.colors.surfaceContainerHighest,
              borderRadius: radius,
              border: expressiveToolbar
                  ? Border.fromBorderSide(context.navigationControlStroke)
                  : Border.all(color: Colors.black.withValues(alpha: 0.04)),
            ),
            padding: EdgeInsets.symmetric(
              horizontal: Grid.xxs + Grid.half * voiceNoteInsetProgress,
              vertical:
                  5 +
                  extraInset +
                  (landscapeVoiceNote ? 0 : Grid.half * voiceNoteInsetProgress),
            ),
            child: showControls
                ? _ComposerControls(
                    isExpanded: isExpanded,
                    expansion: progress,
                    showSend:
                        hasDraft ||
                        canSend ||
                        attachments.isNotEmpty ||
                        hasPendingUploads ||
                        isSending,
                    isSending: isSending,
                    onSend:
                        canSend && !isSending && !readOnly && !hasPendingUploads
                        ? onSend
                        : null,
                    hasAttachments: attachments.isNotEmpty,
                    textStyle: textStyle,
                    dictationTurns: dictationTurns,
                    reducedMotion: resizeDuration == Duration.zero,
                    draft: controller.text,
                    onEmoji: onEmoji,
                    enabled: !readOnly,
                    onAttachments: onAttachmentTap,
                    showAttachments: showAttachments,
                    attachmentSurface: attachmentSurface,
                    onVoiceNote: onVoiceNote,
                    child: child!,
                  )
                : child,
          ),
        );
        final transcribing = voiceNoteRecorder is ComposerTranscribingLabel;
        final surface = LayoutBuilder(
          builder: (context, constraints) {
            return TweenAnimationBuilder<double>(
              tween: Tween(end: transcribing ? 1.0 : 0.0),
              duration: resizeDuration == Duration.zero
                  ? Duration.zero
                  : const Duration(milliseconds: 260),
              curve: Curves.easeInOutCubic,
              child: transcribing ? null : composer,
              builder: (context, progress, editor) {
                var labelHeight = 0.0;
                if (progress > 0 || transcribing) {
                  final label = TextPainter(
                    text: const TextSpan(
                      text: ComposerTranscribingLabel.label,
                      style: messageBodyTextStyle,
                    ),
                    textScaler: MediaQuery.textScalerOf(context),
                    textDirection: Directionality.of(context),
                  )..layout();
                  labelHeight = label.height + 2 * messageBubbleVerticalInset;
                  label.dispose();
                }
                return Align(
                  heightFactor: 1,
                  child: SizedBox(
                    width: constraints.maxWidth,
                    child: ConcentricSheetSurface(
                      key: const ValueKey('composer-concentric-surface'),
                      animateGeometry: true,
                      enabled: true,
                      usesGlass: true,
                      capsule:
                          transcribing || (usesCapsule && !fixedTextCorners),
                      fixedRadius: fixedTextCorners,
                      color: context.colors.surfaceContainerHighest,
                      padding: EdgeInsets.zero,
                      providesSheetSurface: false,
                      minimumRadius: radius.topLeft.x,
                      contentClipRadius: radius.topLeft.x,
                      child: Stack(
                        alignment: Alignment.center,
                        children: [
                          if (editor != null)
                            ClipRect(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  SizedBox(height: labelHeight * progress),
                                  Align(
                                    heightFactor: 1 - progress,
                                    alignment: Alignment.bottomCenter,
                                    child: OverflowBox(
                                      fit: OverflowBoxFit.deferToChild,
                                      minWidth: constraints.maxWidth,
                                      maxWidth: constraints.maxWidth,
                                      child: Opacity(
                                        opacity: 1 - progress,
                                        child: editor,
                                      ),
                                    ),
                                  ),
                                ],
                              ),
                            ),
                          if (transcribing)
                            voiceNoteRecorder!
                          else if (progress > 0)
                            Positioned.fill(
                              child: IgnorePointer(
                                child: ExcludeSemantics(
                                  child: Center(
                                    child: Opacity(
                                      opacity: progress,
                                      child: const ComposerTranscribingLabel(),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            );
          },
        );
        return _withRemoveAction(
          context,
          expressiveToolbar
              ? Material(
                  key: const ValueKey('composer-floating-material'),
                  color: toolbarSurface(context),
                  surfaceTintColor: Colors.transparent,
                  elevation: 0,
                  borderRadius: radius,
                  animationDuration: Duration.zero,
                  clipBehavior: Clip.antiAlias,
                  child: surface,
                )
              : surface,
        );
      },
    );
  }

  Widget _withRemoveAction(BuildContext context, Widget composer) => Column(
    mainAxisSize: MainAxisSize.min,
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      AnimatedSwitcher(
        duration: MediaQuery.disableAnimationsOf(context)
            ? Duration.zero
            : const Duration(milliseconds: 150),
        transitionBuilder: (child, animation) => SizeTransition(
          sizeFactor: animation,
          alignment: Alignment.bottomCenter,
          child: FadeTransition(opacity: animation, child: child),
        ),
        child:
            removeEmptyEdit == null ||
                canSend ||
                hasPendingUploads ||
                isSending ||
                voiceNoteRecorder != null
            ? const SizedBox.shrink()
            : Center(
                child: _RemoveQueuedMessageButton(onPressed: removeEmptyEdit!),
              ),
      ),
      composer,
    ],
  );

  Widget _buildTextField(BuildContext context) {
    return Actions(
      actions: {
        UndoTextIntent: _ComposerHistoryAction<UndoTextIntent>(controller),
        RedoTextIntent: _ComposerHistoryAction<RedoTextIntent>(controller),
      },
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: onKeyEvent,
        child: _buildEditableField(context),
      ),
    );
  }

  Widget _buildEditableField(BuildContext context) {
    return TextField(
      textAlignVertical: TextAlignVertical.center,
      onTap: onTextTap,
      controller: controller,
      focusNode: focusNode,
      readOnly: readOnly,
      inputFormatters: [_ComposerChipEditingFormatter(controller)],
      keyboardType: TextInputType.multiline,
      textCapitalization: TextCapitalization.sentences,
      textInputAction: TextInputAction.newline,
      contextMenuBuilder: contextMenuBuilder,
      // Flutter's Cupertino magnifier rebuilds its overlay on every
      // selection-handle update. Keep the iOS handles and native edit menu,
      // but let the handles track the finger directly here.
      magnifierConfiguration: defaultTargetPlatform == TargetPlatform.iOS
          ? TextMagnifierConfiguration.disabled
          : null,
      stylusHandwritingEnabled: stylusHandwritingEnabledFor(controller.text),
      contentInsertionConfiguration: ContentInsertionConfiguration(
        allowedMimeTypes: _pastedImageMimeTypes,
        onContentInserted: onContentInserted,
      ),
      minLines: 1,
      maxLines: 10,
      style: textStyle,
      decoration: InputDecoration(
        hintText: resolvedHint,
        hintMaxLines: 1,
        hintStyle: textStyle.copyWith(color: context.colors.onSurfaceVariant),
        filled: expressiveToolbar ? false : null,
        constraints: expressiveToolbar ? const BoxConstraints() : null,
        border: InputBorder.none,
        enabledBorder: InputBorder.none,
        focusedBorder: InputBorder.none,
        contentPadding: EdgeInsets.symmetric(
          horizontal: Grid.half,
          vertical: controller.text.isEmpty ? 0 : Grid.half,
        ),
        isDense: true,
      ),
    );
  }
}

/// Size to the draft, allowing scrolling earlier when a landscape keyboard
/// leaves too little room for the editor and its controls.
class _ComposerEditingContent extends HookWidget {
  const _ComposerEditingContent({
    required this.textStyle,
    required this.attachmentStrip,
    required this.errorLabel,
    required this.errorText,
    required this.editor,
  });

  final _AttachmentStrip? attachmentStrip;
  final Widget? errorLabel;
  final String? errorText;
  final TextStyle textStyle;
  final Widget editor;

  @override
  Widget build(BuildContext context) {
    final view = View.of(context);
    final keyboardInset = useState(
      view.viewInsets.bottom / view.devicePixelRatio,
    );
    // Hidden behind another tab, it stops following the keyboard and catches
    // up when it shows again.
    final shown = ConversationPaneScope.isShownOf(context);
    useEffect(() {
      if (!shown) return null;
      keyboardInset.value = view.viewInsets.bottom / view.devicePixelRatio;
      // Scaffold consumes the inherited IME inset before laying out its body.
      final observer = _ComposerKeyboardMetricsObserver(
        view: view,
        onKeyboardShown: () {},
        onKeyboardHidden: () {},
        onKeyboardInsetChanged: (pixels) =>
            keyboardInset.value = pixels / view.devicePixelRatio,
      );
      WidgetsBinding.instance.addObserver(observer);
      return () {
        WidgetsBinding.instance.removeObserver(observer);
        observer.dispose();
      };
    }, [view, shown]);
    final size = MediaQuery.sizeOf(context);
    final landscape = size.width > size.height;
    final safeTop = view.viewPadding.top / view.devicePixelRatio;
    final gutter = MediaQuery.viewPaddingOf(context).bottom + Grid.xxs;
    final top = landscape
        ? math.max(safeTop, FrostedScaffold.visibleHeaderHeightOf(context))
        : safeTop;
    final available = size.height - keyboardInset.value - top - gutter;
    const stackedInsets = 44 + _composerRowGap;
    final scaler = MediaQuery.textScalerOf(context);
    final direction = Directionality.of(context);
    final minEditor = useMemoized(() {
      final line = TextPainter(
        text: TextSpan(text: 'M', style: textStyle),
        textScaler: scaler,
        textDirection: direction,
      )..layout();
      final height = line.height.ceilToDouble() + 2 * Grid.half + 2;
      line.dispose();
      return height;
    }, [scaler, direction, textStyle]);
    final keyboardOpen = keyboardInset.value > 0;
    final maxHeight = !keyboardOpen && !landscape
        ? double.infinity
        : landscape
        ? math.max(minEditor, available - stackedInsets)
        : math.max(minEditor, available / 2 - stackedInsets);
    final inlineAttachment =
        keyboardOpen &&
        attachmentStrip != null &&
        (landscape || maxHeight < minEditor * 2 + 80);
    final errorBudget = math.max(
      0.0,
      maxHeight -
          minEditor -
          (attachmentStrip != null && !inlineAttachment ? 80 : 0),
    );
    // Android used to draw the error uncapped. When the keyboard leaves it
    // less than a line, toast it instead so a failed upload is never silent.
    final toastError =
        defaultTargetPlatform == TargetPlatform.android &&
        errorText != null &&
        errorBudget < minEditor;
    final toastedError = toastError ? errorText : null;
    useEffect(() {
      if (toastedError == null) return null;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (context.mounted) {
          showBuzzToast(context, toastedError, kind: ToastKind.error);
        }
      });
      return null;
    }, [toastedError]);
    final content = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!inlineAttachment && attachmentStrip != null) ...[
          ConstrainedBox(
            constraints: BoxConstraints(
              maxHeight: math.max(
                0,
                maxHeight -
                    minEditor -
                    Grid.xxs -
                    (errorLabel == null || toastError ? 0 : minEditor),
              ),
            ),
            child: attachmentStrip,
          ),
          const SizedBox(height: Grid.xxs),
        ],
        if (errorLabel != null && !toastError)
          ConstrainedBox(
            constraints: BoxConstraints(maxHeight: errorBudget),
            child: SingleChildScrollView(primary: false, child: errorLabel),
          ),
        Flexible(child: Center(heightFactor: 1, child: editor)),
      ],
    );
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: maxHeight),
      child: Row(
        children: [
          if (inlineAttachment)
            SizedBox(
              width:
                  attachmentStrip!.attachments.first.kind ==
                      DraftAttachmentKind.voiceNote
                  ? 96
                  : attachmentStrip!.attachments.length > 1
                  ? 104
                  : 72,
              child: attachmentStrip,
            ),
          if (inlineAttachment) const SizedBox(width: Grid.xxs),
          Expanded(
            key: const ValueKey('composer-editor-column'),
            child: content,
          ),
        ],
      ),
    );
  }
}

/// Drag the compose bar downward to put the keyboard away.
///
/// Continues the gesture the message list starts: once your finger reaches the
/// composer, keep pulling down and the keyboard goes with it. Uses a raw
/// [Listener] rather than a `GestureDetector` on purpose — a gesture recognizer
/// here would enter the arena against the `TextField` and could steal taps,
/// caret placement, and selection drags. A [Listener] only observes.
class _DragDownToDismissKeyboard extends HookWidget {
  final Widget child;

  const _DragDownToDismissKeyboard({required this.child});

  @override
  Widget build(BuildContext context) {
    // A ref, not state: pointer travel must not rebuild the composer, which
    // would churn the TextField mid-gesture.
    final downwardTravel = useRef(0.0);
    final startedInEditable = useRef(false);

    return Listener(
      onPointerDown: (event) {
        downwardTravel.value = 0;
        final hitTest = HitTestResult();
        RendererBinding.instance.hitTestInView(
          hitTest,
          event.position,
          event.viewId,
        );
        startedInEditable.value = hitTest.path.any(
          (entry) => entry.target is RenderEditable,
        );
      },
      onPointerCancel: (_) {
        downwardTravel.value = 0;
        startedInEditable.value = false;
      },
      onPointerUp: (_) {
        downwardTravel.value = 0;
        startedInEditable.value = false;
      },
      onPointerMove: (event) {
        if (startedInEditable.value) return;
        final dy = event.delta.dy;
        if (dy <= 0) {
          downwardTravel.value = 0;
          return;
        }
        downwardTravel.value += dy;
        if (downwardTravel.value < keyboardDismissDragThreshold) return;
        downwardTravel.value = 0;
        dismissKeyboard(context);
      },
      child: child,
    );
  }
}

class _RemoveQueuedMessageButton extends StatelessWidget {
  const _RemoveQueuedMessageButton({required this.onPressed});
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    return TextButton(
      style: TextButton.styleFrom(
        padding: EdgeInsets.zero,
        foregroundColor: context.colors.onSurface,
        minimumSize: const Size(0, 44),
      ),
      onPressed: onPressed,
      child: ConcentricSheetSurface(
        enabled: ios,
        usesGlass: ios,
        capsule: true,
        minimumRadius: Radii.full,
        padding: EdgeInsets.zero,
        providesSheetSurface: false,
        child: DecoratedBox(
          decoration: ShapeDecoration(
            color: ios
                ? Colors.transparent
                : context.colors.surfaceContainerHighest,
            shape: const StadiumBorder(),
          ),
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(10, 7, 12, 7),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Icon(BuzzIcons.x, size: 16),
                const SizedBox(width: 6),
                const Flexible(child: Text('Remove queued message')),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
