part of '../channel_detail_page.dart';

extension on _ResolvedChannelDetailPage {
  Widget? _useComposerDock(
    WidgetRef ref, {
    required Channel resolvedChannel,
    required String? currentPubkey,
    required bool stableStreamChrome,
    required bool showsComposer,
    required bool outboxSupported,
    required TextOutboxScope? outboxScope,
    required List<MainTimelineEntry> timelineEntries,
    required FocusNode composerFocusNode,
    required ObjectRef<VoidCallback?> restoreComposerFocus,
    required ValueNotifier<double> composerDockHeight,
    required Widget? refreshNotice,
    required Widget? outboxRows,
    required String? selectedAssistant,
    required ComposerAudience? audience,
    required Future<void> Function()? openAssistantPicker,
    required Widget? assistantNotice,
    required Set<String> busyAgents,
    required bool connected,
  }) {
    final sendMessage = ref.read(
      personalChat ? meSendMessageProvider : sendMessageProvider,
    );
    final queueText = ref.read(queueConversationTextProvider);
    final mePlacement = personalChat ? ref.watch(meGroupsProvider) : null;

    Future<void> submit(
      String content,
      List<String> mentionPubkeys, {
      List<List<String>> mediaTags = const [],
    }) async {
      if (!placementKnown) {
        ref.invalidate(meGroupsProvider);
        throw StateError('Reconnect to verify this chat before sending.');
      }
      var recipients = mentionPubkeys;
      if (personalChat) {
        if (!resolvedChannel.isPersonalChat(
          ref.read(myPubkeyProvider),
          mePlacement?.asData?.value.channels ?? const [],
        )) {
          throw StateError('Refresh Solo before sending to this chat.');
        }
        recipients = await meRecipients(
          ref,
          channel.id,
          selectedAssistant,
          mentionPubkeys,
          toolbar:
              ComposerSendOrigin.implicitAgents ??
              audience?.toolbar ??
              const [],
        );
      }
      final donate = activeShareSuggestionDonor(ref);
      final displayName = resolvedChannel.displayLabel(
        currentPubkey: ref.read(myPubkeyProvider),
      );
      await sendMessage.call(
        channelId: channel.id,
        content: content,
        mentionPubkeys: recipients,
        channel: resolvedChannel,
        mediaTags: mediaTags,
      );
      donate(
        channelId: channel.id,
        displayName: displayName,
        recipientCount: resolvedChannel.memberCount - 1,
      );
    }

    Future<void> queueOffline(
      String id,
      String text,
      String content,
      List<String> recipients,
      List<List<String>> tags, {
      NostrEvent? possiblySent,
    }) {
      if (!placementKnown) {
        ref.invalidate(meGroupsProvider);
        throw StateError('Reconnect to verify this chat before sending.');
      }
      final scope = outboxScope ?? ref.read(textOutboxScopeProvider);
      var implicitAgents = const <String>[];
      if (personalChat) {
        if (!resolvedChannel.isPersonalChat(
          scope?.pubkey,
          mePlacement?.asData?.value.channels ?? const [],
        )) {
          throw StateError('Refresh Solo before sending to this chat.');
        }
        if (recipients.isEmpty) {
          final agent = selectedAssistant;
          if (agent == null) {
            throw StateError('Choose an agent before sending.');
          }
          recipients = implicitAgents = [agent];
        } else {
          // The stack's agents were never typed; each is rechecked as owned
          // before delivery.
          implicitAgents = [
            for (final key in recipients)
              if ((ComposerSendOrigin.implicitAgents ??
                      audience?.toolbar ??
                      const [])
                  .contains(key))
                key,
          ];
        }
      }
      return queueText(
        scope: scope,
        id: id,
        channelId: channel.id,
        channel: resolvedChannel,
        text: text,
        content: content,
        recipients: recipients,
        tags: tags,
        personal: personalChat,
        implicitSoloAgents: implicitAgents,
        possiblySent: possiblySent,
      );
    }

    final inventory = personalChat
        ? ref.watch(meAssistantsProvider).value
        : null;
    final labels = personalChat
        ? queueMemberLabels(ref, channel.id)
        : const <(String, String)>[];
    final directory = [
      for (final a in inventory ?? const <AgentDirectoryEntry>[])
        (a.pubkey, a.displayName ?? ''),
      for (final a in audience?.agents ?? const <ComposerAudienceAgent>[])
        (a.pubkey, a.label),
    ];
    final rosterPending =
        personalChat &&
        (ref.watch(channelMembersProvider(channel.id)).asData == null ||
            ref.watch(
                  relaySessionProvider.select((session) => session.status),
                ) !=
                SessionStatus.connected);
    final loadingNames = labels.isEmpty;
    final queueNames = useMemoized(
      () => personalChat
          ? QueueNames(labels, loading: loadingNames, aliases: directory)
          : null,
      [personalChat, loadingNames, ...labels, null, ...directory],
    );
    useEffect(() => queueNames?.dispose, [queueNames]);
    final queueScope =
        '${ref.watch(relayConfigProvider).baseUrl}/$currentPubkey/${channel.id}';
    // A cached composer still sends with the current channel and outbox scope.
    final sendAction = useRef<ComposeBarOnSend>(submit);
    sendAction.value = submit;
    final queueAction = useRef<ComposeBarOnQueueText>(queueOffline);
    queueAction.value = queueOffline;
    final latestOwnMessage = useMemoized(
      () => stableStreamChrome && showsComposer
          ? latestOwnTimelineMessage(
              timelineEntries.reversed.map((entry) => entry.message),
              viewer: currentPubkey,
            )
          : null,
      [stableStreamChrome, showsComposer, timelineEntries, currentPubkey],
    );
    final ownMessageScope = useMemoized(
      () => latestOwnMessage == null
          ? const <TimelineMessage>[]
          : [latestOwnMessage],
      [latestOwnMessage],
    );
    // Retry also checks resolved mentions and implicit recipients after
    // the membership lookup, before loading any files.
    // Legacy uploads persisted the header, independently of the picker.
    final soloDestination = selectedAssistant ?? '';
    ComposerAudience? editAudience() {
      if (audience == null) return null;
      final store = ref.read(soloQueueStore(queueScope));
      final row = store.editing;
      if (row == null) return null;
      final keys =
          (row['implicit'] as List?)?.cast<String>() ??
          ((row['mentions'] as List).isEmpty
              ? [row['agent'] as String]
              : (row['mentions'] as List)
                    .cast<String>()
                    .where((key) => audience.agents.any((a) => a.pubkey == key))
                    .toList());
      // Legacy rows saved the header separately from the effective toolbar.
      // Preserve what this editor shows even if preview work is interrupted.
      row['editToolbar'] = keys;
      void saveSelection() {
        store.changed();
        unawaited(
          store.save().catchError((Object _) {
            store.failEdit(
              row,
              'Couldn’t save recipients. Check the selection and retry.',
            );
          }),
        );
      }

      return ComposerAudience(
        agents: audience.agents,
        loading: audience.loading,
        toolbar: keys,
        savedQueueEnds: () {
          final ends = <int, int>{};
          for (final m in queueMentions(row)) {
            if ((ends[m.start] ?? 0) < m.end) ends[m.start] = m.end;
          }
          return ends;
        },
        onQueueAudience: (resolved, typed, unresolved, code) {
          if (!identical(store.editing, row)) return;
          if (resolved == null) {
            row['resolving'] = true;
            return;
          }
          final previous = (row['reserved'] as List?)?.cast<String>();
          final old = queueMentions(row);
          final ends = {for (final t in typed) t.start: t.end};
          var cursor = 0;
          bool literal(QueueMention m) {
            while (cursor < code.length && code[cursor].end <= m.start) {
              cursor++;
            }
            return cursor < code.length &&
                code[cursor].start < m.start &&
                m.end < code[cursor].end;
          }

          final ranges =
              <QueueMention>{
                for (final m in old)
                  if (!literal(m) &&
                      (unresolved.contains(m.start) ||
                          (ends[m.start] ?? m.end) < m.end))
                    m,
                for (final m in typed)
                  (start: m.start, end: m.end, pubkey: m.pubkey),
              }.toList()..sort((a, b) {
                final start = a.start.compareTo(b.start);
                if (start != 0) return start;
                final end = a.end.compareTo(b.end);
                return end != 0 ? end : a.pubkey.compareTo(b.pubkey);
              });
          // Old queues lack ranges. Retain their unlocated keys until
          // the roster resolves the text, but never revive deleted ranges.
          final unknown =
              (row['reservedUnknown'] as List?)?.cast<String>() ??
              (row['reservedTyped'] as List?)?.cast<String>() ??
              (previous ?? (row['mentions'] as List).cast<String>()).where(
                (key) => !keys.contains(key),
              );
          final located = {for (final m in ranges) m.pubkey};
          final missing = [
            for (final key in unknown)
              if (!located.contains(key) &&
                  (unresolved.isNotEmpty ||
                      (typed.isNotEmpty &&
                          !(queueNames?.known.contains(key) ?? false))))
                key,
          ];
          // Recovery reads one current roster for all edits. Persist only
          // uncertainty, never a copy of every missing member per draft.
          final incomplete =
              (rosterPending ||
                  queueNames?.loading == true ||
                  queueNames?.missing.isNotEmpty == true) &&
              hasQueueMention(row['text'] as String);
          final namesChanged =
              (row['incompleteRoster'] == true) != incomplete ||
              row.containsKey('possibleNames') ||
              !listEquals(old, ranges) ||
              !listEquals(
                (row['reservedUnknown'] as List?)?.cast<String>(),
                missing,
              );
          if (namesChanged) {
            saveQueueMentions(row, ranges);
            row['reservedUnknown'] = missing;
            row.remove('possibleNames');
            row['incompleteRoster'] = incomplete;
            row.remove('reservedTyped');
          }
          resolved = <String>{...resolved, ...located, ...missing}.toList();
          final pending = row.remove('resolving') == true;
          if (!pending && !namesChanged && listEquals(previous, resolved)) {
            return;
          }
          // The scheduler runs after this frame. Update the reservation
          // before it runs, and notify listeners outside the build.
          row['reserved'] = resolved;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!identical(store.editing, row) ||
                !identical(row['reserved'], resolved)) {
              return;
            }
            saveSelection();
          });
        },
        onToolbarChanged: (next) {
          if (!identical(store.editing, row)) return;
          row['resolving'] = true;
          row['implicit'] = next;
          row['editToolbar'] = next;
          saveSelection();
        },
      );
    }

    Widget composer(
      ComposeBarOnSend submit, [
      String? editText,
      Widget? queue,
      ValueChanged<String>? onEditChanged,
      VoidCallback? removeEmptyEdit,
    ]) => ComposeBar(
      soloDestination: personalChat ? soloDestination : null,
      soloFollowUps: personalChat && editText == null,
      focusOnOpen:
          focusComposer && (personalChat || initialThreadRootId == null),
      audience: !personalChat
          ? null
          : editText == null
          ? audience
          : editAudience(),
      onMissingRecipient:
          editText == null && personalChat && selectedAssistant == null
          ? () async => await openAssistantPicker?.call()
          : null,
      onQueuedEditChanged: onEditChanged == null
          ? null
          : (value, before, after, cuts) {
              final row = ref.read(soloQueueStore(queueScope)).editing;
              if (row != null && row['text'] != value && audience != null) {
                moveQueueMentions(row, value, before, after, cuts);
                row['resolving'] = true;
              }
              onEditChanged(value);
            },
      removeEmptyEdit: removeEmptyEdit,
      interactionLocked:
          editText != null &&
          ref.read(soloQueueStore(queueScope)).removing != null,
      queuedEditText: editText,
      queuedBindings: editText == null
          ? const []
          : ref.read(soloQueueStore(queueScope)).editing?['bindings']
                    as List? ??
                const [],
      onQueuedBindingsChanged: editText == null
          ? null
          : (bindings) {
              final store = ref.read(soloQueueStore(queueScope));
              store.editing?['bindings'] = bindings;
            },
      aboveComposer: queue,
      channelId: channel.id,
      focusNode: editText == null ? composerFocusNode : null,
      prefillScopeMessages: personalChat || resolvedChannel.isDm
          ? null
          : stableStreamChrome
          ? ownMessageScope
          : [for (final entry in timelineEntries) entry.message],
      onFocusRestorerChanged: editText != null
          ? null
          : (restoreFocus) => restoreComposerFocus.value = restoreFocus,
      channelName: resolvedChannel.isDm ? '' : resolvedChannel.name,
      onQueueText: editText == null && outboxSupported
          ? stableStreamChrome
                ? (id, text, content, recipients, tags, {possiblySent}) =>
                      queueAction.value(
                        id,
                        text,
                        content,
                        recipients,
                        tags,
                        possiblySent: possiblySent,
                      )
                : queueOffline
          : null,
      onSend: submit,
    );
    final stableComposer = useMemoized(
      () => stableStreamChrome && showsComposer
          ? composer(
              (content, recipients, {mediaTags = const []}) =>
                  sendAction.value(content, recipients, mediaTags: mediaTags),
            )
          : null,
      [
        stableStreamChrome,
        showsComposer,
        channel.id,
        resolvedChannel.name,
        currentPubkey,
        focusComposer,
        initialThreadRootId,
        composerFocusNode,
        ownMessageScope,
        outboxSupported,
      ],
    );

    if (!showsComposer) return null;

    return Align(
      alignment: Alignment.bottomCenter,
      child: ComposerDockSizeReporter(
        key: const ValueKey('channel-composer-dock'),
        onHeightChanged: (height) {
          if ((composerDockHeight.value - height).abs() < 0.5) return;
          composerDockHeight.value = height;
        },
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ?refreshNotice,
            BestieTranscriptionStatus(channelId: channel.id),
            ?assistantNotice,
            ?outboxRows,
            if (personalChat)
              Flexible(
                child: SoloFollowUps(
                  key: ValueKey(queueScope),
                  scope: queueScope,
                  queueNames: queueNames,
                  agent: selectedAssistant,
                  busy: busyAgents.contains(selectedAssistant),
                  busyAgents: busyAgents,
                  agents: {
                    for (final agent
                        in audience?.agents ?? const <ComposerAudienceAgent>[])
                      agent.pubkey,
                  },
                  connected: placementKnown && connected,
                  channelId: channel.id,
                  send: submit,
                  composer: composer,
                ),
              )
            else
              stableComposer ?? composer(submit),
          ],
        ),
      ),
    );
  }
}
