import 'dart:async';
import '../../shared/drafts/compose_drafts_provider.dart';
import '../../shared/profile/user_cache_provider.dart';
import 'package:flutter/foundation.dart';
import 'solo_queue_store.dart';
import '../../shared/mentions/mention_bindings.dart';
import 'queued_event_journal.dart';
import '../../shared/relay/nostr_models.dart';

import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/settings/follow_up_behavior.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import 'agent_activity/observer_models.dart';
import 'compose_bar.dart';
import 'composer_send_origin.dart';
import 'queued_follow_up_row.dart';
import 'agent_activity/observer_subscription.dart';

typedef _Row = Map<String, dynamic>;

class SoloFollowUps extends HookConsumerWidget {
  const SoloFollowUps({
    super.key,
    required this.scope,
    required this.agent,
    required this.busy,
    this.busyAgents = const {},
    this.agents = const {},
    this.queueNames,
    required this.connected,
    required this.channelId,
    required this.send,
    required this.composer,
  });
  final QueueNames? queueNames;
  final String scope;
  final String? agent;
  final bool busy, connected;
  final Set<String> busyAgents, agents;
  final String channelId;
  final ComposeBarOnSend send;
  final Widget Function(
    ComposeBarOnSend, [
    String? editText,
    Widget? queue,
    ValueChanged<String>? onEditChanged,
    VoidCallback? removeEmptyEdit,
  ])
  composer;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final store = ref.watch(soloQueueStore(scope));
    useListenable(store);
    final view = useMemoized(() => _QueueView(context, ref, store, this), [
      store,
    ]);
    useEffect(() => view.dispose, [view]);
    view.update(this);
    return view.build(context);
  }
}

class _QueueView implements SoloQueueView {
  _QueueView(this.context, this.ref, this.store, this.widget) {
    store.views.add(this);
    if (!store.loading && !store.restoreFailed) restored();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && store.views.length > 1 && editing != null) store.changed();
    });
  }

  @override
  bool holds(Set<String> keys) => overlaps(keys) || blocked(keys);

  @override
  void restored() {
    if (!mounted) return;
    if (rows.isNotEmpty || editing != null) holdForActivity(typingGrace);
    scheduleMicrotask(() async {
      if (!mounted || store.committedDraftIds.isEmpty) return;
      final drafts = ref.read(composeDraftsProvider.notifier);
      final id = drafts.draftFor(widget.channelId)?.outboxId;
      if (id != null && store.committedDraftIds.contains(id)) {
        await drafts.releaseOutboxDraft(widget.channelId, id);
      }
    });
  }

  final BuildContext context;
  final WidgetRef ref;
  final SoloQueueStore store;
  SoloFollowUps widget;
  bool get mounted => context.mounted;
  void setState(VoidCallback change) {
    change();
    store.changed();
  }

  List<_Row> get rows => store.rows;
  final surfaceKeys = <_Row, GlobalKey>{};
  GlobalKey rowKey(_Row row) => surfaceKeys.putIfAbsent(row, GlobalKey.new);
  _Row? departing;
  bool inserted = false;
  bool get sending => store.delivering != null || store.removing != null;
  final leases = <String, Timer>{};
  final _history = <String, (String, List<ObserverFrame>, (int, int))>{};
  final activityByAgent = <String, (int, int)>{};
  static const heartbeatGrace = Duration(seconds: 25);
  static const typingGrace = Duration(seconds: 8);

  Set<String> recipients(SoloFollowUps destination, List<String> mentions) =>
      mentions.isEmpty ? {?destination.agent} : mentions.toSet();
  Set<String> targets(_Row row) {
    if (identical(row, editing) || row['held'] == true) {
      final reserved = row['reserved'] as List?;
      if (reserved != null) return reserved.cast<String>().toSet();
    }
    final mentions = (row['mentions'] as List).cast<String>();
    if (mentions.isNotEmpty) return mentions.toSet();
    return (row['agents'] as List?)?.cast<String>().toSet() ??
        {if (row['agent'] != null) row['agent'] as String};
  }

  bool canRoute(_Row row) =>
      row['agents'] == null ||
      (row['mentions'] as List).isNotEmpty ||
      row['agent'] == widget.agent;
  bool blocked(Set<String> keys) => keys.any(
    (key) =>
        widget.busyAgents.contains(key) ||
        (key == widget.agent && widget.busy) ||
        leases.containsKey(key),
  );
  int get editSlot => (editing?['position'] as int? ?? 0).clamp(0, rows.length);

  // The editor occupies a logical slot even though it is rendered separately.
  Iterable<_Row> get scheduled sync* {
    final edit = editing;
    for (final (index, row) in rows.indexed) {
      if (edit != null && index == editSlot) yield edit;
      yield row;
    }
    if (edit != null && editSlot == rows.length) yield edit;
  }

  void removeRow(_Row row) {
    final index = rows.indexOf(row);
    if (index < 0) return;
    if (index < editSlot) editing!['position'] = editSlot - 1;
    rows.removeAt(index);
  }

  final _checked = <String>{};
  final _attempted = <String>{};
  int _generation = 0;
  @override
  void retryNames() {
    _generation++;
    ref.read(userCacheProvider.notifier).retryMissingNames(_attempted);
    _attempted.clear();
    _checked.clear();
    if (mounted) store.changed();
  }

  void checkAliases(Set<String> keys) {
    if (!widget.connected || keys.isEmpty) return;
    final batch = keys.difference(_attempted);
    final generation = _generation;
    if (batch.isEmpty) return;
    _attempted.addAll(batch);
    scheduleMicrotask(() async {
      if (!mounted) return;
      try {
        if (await ref
                .read(userCacheProvider.notifier)
                .verifyQueueNames(batch.toList()) &&
            generation == _generation &&
            mounted &&
            widget.connected) {
          final cache = ref.read(userCacheProvider);
          final before = _checked.length;
          _checked.addAll(
            batch.where(
              (key) =>
                  QueueNames.missingName(key, cache[key]?.displayName ?? ''),
            ),
          );
          if (_checked.length != before) store.changed();
        }
      } catch (_) {
        // Keep the reservation until a reconnect or profile update.
      }
    });
  }

  Set<String>? reservations(_Row row) {
    final keys = targets(row);
    if (!identical(row, editing) && row['held'] != true) return keys;
    if (identical(row, editing) && row['resolving'] == true) return null;
    final names = widget.queueNames;
    if (names == null) return keys;
    final extra = names.forRow(
      row,
      editing: identical(row, editing),
      onReady: () {
        if (mounted && identical(widget.queueNames, names)) store.changed();
      },
    );
    if (extra == null) return null;
    // Legacy rows have no span for some saved names. Once the directory
    // can identify them, reserve only those still present in the text.
    final toolbar = row['implicit'] as List? ?? const [];
    final excluded = names.excluded(row);
    final picked = {
      for (final b in row['bindings'] as List? ?? const []) b['pubkey'],
    };
    final retained = <String>{};
    for (final m in queueMentions(row)) {
      if (!excluded.contains(m.start) &&
          (!names.known.contains(m.pubkey) || picked.contains(m.pubkey))) {
        retained.add(m.pubkey);
      }
    }
    for (final m in queueMentions(row)) {
      if (!retained.contains(m.pubkey) && !toolbar.contains(m.pubkey)) {
        keys.remove(m.pubkey);
      }
    }
    final unknown = row['reservedUnknown'] as List? ?? const [];
    for (final key in unknown) {
      if (names.known.contains(key) && !toolbar.contains(key)) keys.remove(key);
    }
    final ambiguous = names.unlocated(row);
    checkAliases(ambiguous);
    return keys
      ..addAll(extra)
      ..addAll(ambiguous.difference(_checked));
  }

  bool overlaps(Set<String> keys) =>
      scheduled.any((r) => reservations(r)?.any(keys.contains) ?? true);

  void holdForActivity(Duration duration, [Iterable<String>? agents]) {
    if (!ref.read(followUpBehavior) && rows.isEmpty) return;
    for (final key in agents ?? {?widget.agent, ...rows.expand(targets)}) {
      leases.remove(key)?.cancel();
      leases[key] = Timer(duration, () {
        if (mounted) setState(() => leases.remove(key));
      });
    }
  }

  void dispose() {
    store.views.remove(this);
    scheduleMicrotask(store.wakeOutbox);
    if (store.views.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (store.views.isNotEmpty) store.changed();
      });
    }
    for (final timer in leases.values) {
      timer.cancel();
    }
  }

  _Row? get editing => store.editing;
  set editing(_Row? value) => store.editing = value;
  String? get error => store.error;
  set error(String? value) => store.error = value;

  void update(SoloFollowUps next) {
    final oldWidget = widget;
    widget = next;
    if (!setEquals(oldWidget.busyAgents, next.busyAgents) ||
        oldWidget.busy != next.busy) {
      scheduleMicrotask(store.wakeOutbox);
    }
    if (oldWidget.queueNames != next.queueNames) {
      scheduleMicrotask(store.wakeOutbox);
      final known = next.queueNames?.known ?? const <String>{};
      _checked.removeAll(known);
      _attempted.removeAll(known);
    }
    if (widget.agent != oldWidget.agent ||
        (!oldWidget.connected && widget.connected)) {
      if (!oldWidget.connected && widget.connected) {
        _generation++;
        _checked.clear();
        _attempted.clear();
      }
      activityByAgent.clear();
      holdForActivity(typingGrace);
    }
  }

  _Row? get nextForAgent {
    if (store.preparingEdit) return null;
    final earlier = <String>{};
    var pending = false;
    for (final row in scheduled) {
      final keys = reservations(row);
      if (keys == null) {
        // Start all pending holds in this pass so the worker sees one batch.
        pending = true;
        continue;
      }
      if (pending) continue;
      final held =
          store.submitting.contains(row) ||
          identical(row, editing) ||
          row['held'] == true ||
          row['unconfirmed'] == true ||
          (row['sending'] == true && row['signed'] == null);
      if (!held &&
          canRoute(row) &&
          !blocked(keys) &&
          !keys.any(earlier.contains)) {
        return row;
      }
      earlier.addAll(keys);
    }
    return null;
  }

  void scheduleDelivery() {
    if (rows.isEmpty || sending) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final next = nextForAgent;
      if (!mounted ||
          ModalRoute.of(context)?.isCurrent == false ||
          sending ||
          next == null ||
          error != null ||
          blocked(targets(next)) ||
          !widget.connected) {
        return;
      }
      unawaited(deliver(next, automatic: true));
    });
  }

  Future<void> save() {
    store.changed();
    return store.save();
  }

  Map<String, dynamic> draftFields(String content) {
    final draft = ComposerSendOrigin.draft;
    if (draft == null || !content.startsWith(draft.wireText)) return {};
    return {
      'editText': draft.text + content.substring(draft.wireText.length),
      'bindings': draft.bindings,
      if (ComposerSendOrigin.schedulingRanges case final ranges?) ...{
        'reservedRanges': ranges,
        'reservedUnknown': <String>[],
      },
    };
  }

  Future<void> submit(
    SoloFollowUps destination,
    String content,
    List<String> mentions, {
    List<List<String>> mediaTags = const [],
  }) async {
    final offline = ComposerSendOrigin.offlineOutbox;
    final reserve = ComposerSendOrigin.reserveDraft;
    var draftId = ComposerSendOrigin.offlineDraftId;
    final retry = ComposerSendOrigin.retryingOfflineDraft;
    final possibleOwner =
        retry &&
        draftId != null &&
        !draftId.startsWith('plain-') &&
        !draftId.startsWith('ordered-');
    if (ref.read(followUpBehavior) || possibleOwner) {
      try {
        await store.ensureReady();
      } catch (_) {
        if (possibleOwner || offline == null || reserve == null) rethrow;
        // The independent outbox must check earlier Solo work before sending.
        await reserve('ordered-');
        return ComposerSendOrigin.ordered(offline);
      }
    }
    if (!mounted && offline != null) return;
    final keys = recipients(destination, mentions);
    final enabled = ref.read(followUpBehavior) && keys.isNotEmpty;
    if (offline != null) {
      if (draftId != null) {
        bool alreadyQueued() =>
            rows.any((row) => row['draftId'] == draftId) ||
            editing?['draftId'] == draftId;
        if (alreadyQueued()) await store.pending;
        if (store.committedDraftIds.contains(draftId)) {
          ComposerSendOrigin.didInsertLocalMessage();
          return;
        }
        if (alreadyQueued()) throw StateError('Queue save still pending.');
      }
      final uncertain = scheduled.any(
        (row) =>
            hasQueueMention(row['text'] as String) &&
            (row['incompleteRoster'] == true ||
                row['resolving'] == true ||
                (row['possibleNames'] as List? ?? const []).any(
                  keys.contains,
                )) &&
            !targets(row).any(keys.contains),
      );
      if (ComposerSendOrigin.behindRecovery || uncertain) {
        await reserve!('ordered-');
        return ComposerSendOrigin.ordered(offline);
      }
      if (!enabled ||
          (!overlaps(keys) && !(retry && widget.connected && blocked(keys)))) {
        return offline();
      }
    } else if (!enabled || (!blocked(keys) && !overlaps(keys))) {
      holdForActivity(typingGrace, keys);
      await destination.send(content, mentions, mediaTags: mediaTags);
      return;
    }
    if (reserve != null) {
      draftId = await reserve('solo-');
      if (store.committedDraftIds.contains(draftId) ||
          rows.any((r) => r['draftId'] == draftId)) {
        await store.pending;
        if (!store.committedDraftIds.contains(draftId)) {
          throw StateError('Queue save failed.');
        }
        ComposerSendOrigin.didInsertLocalMessage();
        return;
      }
    }
    final row = <String, dynamic>{
      ...draftFields(content),
      'draftId': ?draftId,
      'text': content,
      'mentions': mentions,
      'media': mediaTags,
      'agent': keys.first,
      'agents': keys.toList(),
      'implicit':
          ComposerSendOrigin.implicitAgents ??
          [if (mentions.isEmpty) keys.first],
    };
    // Reserve the recipients immediately across all views, but keep the
    // original row intact until the submission can survive a restart.
    store.submitting.add(row);
    setState(() => rows.add(row));
    try {
      await store.save(submission: row);
    } catch (_) {
      removeRow(row);
      rethrow;
    } finally {
      store.submitting.remove(row);
      store.changed();
    }
    if (offline != null || reserve != null) {
      ComposerSendOrigin.didInsertLocalMessage();
    }
  }

  Future<void> deliver(_Row row, {bool automatic = false}) async {
    bool available() =>
        mounted &&
        widget.connected &&
        rows.contains(row) &&
        !store.submitting.contains(row);
    if (sending || store.preparingEdit || !available()) return;
    if (!canRoute(row)) {
      setState(
        () => error = 'Select the original agent to send this follow-up.',
      );
      return;
    }
    setState(() {
      store.delivering = row;
      departing = row;
      inserted = false;
      error = null;
    });
    try {
      final key = rowKey(row);
      final origin = ComposerSendOrigin.capture(key);
      final animate =
          origin != null && !MediaQuery.disableAnimationsOf(context);
      await Future.wait([
        save(),
        if (animate) Future<void>.delayed(QueuedFollowUpRow.transitionDuration),
      ]);
      if (!available() ||
          !canRoute(row) ||
          (automatic && !identical(nextForAgent, row))) {
        return;
      }
      if (row['draftId'] case final String id) {
        if (!store.committedDraftIds.contains(id)) return;
        final released = await ref
            .read(composeDraftsProvider.notifier)
            .releaseOutboxDraft(widget.channelId, id);
        if (!released) throw StateError('Couldn’t retire queued draft.');
        if (!available() || (automatic && !identical(nextForAgent, row))) {
          return;
        }
      }
      final journal = QueuedEventJournal(
        row['signed'] == null || (!automatic && row['unconfirmed'] == true)
            ? null
            : NostrEvent.fromJson(row['signed'] as Map<String, dynamic>),
        (event) async {
          row['signed'] = event.toJson();
          row.remove('unconfirmed');
          await save();
        },
      );
      final mentions = (row['mentions'] as List).cast<String>();
      final legacyPlain = row['agents'] == null && mentions.isEmpty;
      final recipients = legacyPlain ? [row['agent'] as String] : mentions;
      holdForActivity(typingGrace, targets(row));
      await ComposerSendOrigin.run(
        origin,
        () => ComposerSendOrigin.uponLocalInsertion(
          () {
            if (mounted) setState(() => inserted = true);
          },
          () => journal.run(
            () => ComposerSendOrigin.withAudience(
              (row['implicit'] as List?)?.cast<String>() ??
                  (legacyPlain ? recipients : const <String>[]),
              () => widget.send(
                row['text'] as String,
                recipients,
                mediaTags: [
                  for (final tag in row['media'] as List)
                    (tag as List).cast<String>(),
                ],
              ),
            ),
          ),
        ),
      );
      final index = rows.indexOf(row);
      final beforeEdit = index < editSlot;
      removeRow(row);
      try {
        await save();
      } catch (_) {
        if (beforeEdit && editing != null) editing!['position'] = editSlot + 1;
        rows.insert(index.clamp(0, rows.length), row);
        rethrow;
      }
    } on QueuedDeliveryUnconfirmed {
      row['unconfirmed'] = true;
      await save();
    } catch (_) {
      error = 'Couldn’t send follow-up. Tap Send now to retry.';
    } finally {
      store.delivering = null;
      departing = null;
      store.changed();
    }
  }

  static const _keepError = 'Couldn’t save this edit. Try again.';
  Future<void> keepQueued(_Row row) async {
    if (store.submitting.contains(row)) return;
    if (!identical(editing, row) || row['resolving'] == true) return;

    final held = {
      ...row,
      'held': true,
      if (widget.queueNames?.loading == true) 'incompleteRoster': true,
    }..remove('editText');
    final index = (held.remove('position') as int? ?? 0).clamp(0, rows.length);
    await replaceEditor(row, held, index);
  }

  Future<void> replaceEditor(_Row row, _Row replacement, int slot) async {
    // Commit both sides of the edit in one index update.
    store.submitting.add(replacement);
    store.replacements[replacement] = row;
    rows.insert(slot, replacement);
    final submittedDraft = ComposerSendOrigin.draft;
    if (replacement['held'] == true ||
        submittedDraft == null ||
        submittedDraft.text == row['text']) {
      editing = null;
    }
    try {
      store.changed();
      await store.save(submission: replacement);
      store.finishEdit(row);
    } catch (_) {
      row['position'] = rows.indexOf(replacement).clamp(0, rows.length);
      rows.remove(replacement);
      editing ??= row;
      if (replacement['held'] != true) rethrow;
      store.failEdit(row, _keepError);
    } finally {
      store.submitting.remove(replacement);
      store.replacements.remove(replacement);
      store.changed();
    }
  }

  Future<void> saveEdit(
    String content,
    List<String> mentions, {
    List<List<String>> mediaTags = const [],
  }) async {
    final row = editing;
    if (row == null) return;
    if (store.submitting.contains(row)) {
      throw StateError('Removal in progress.');
    }
    final keys = mentions.isEmpty ? targets(row) : recipients(widget, mentions);
    final slot = editSlot;
    final replacement = <String, dynamic>{
      'draftId': ?row['draftId'],
      'queueId': ?row['queueId'],
      ...draftFields(content),
      'text': content,
      'mentions': mentions,
      'media': [
        for (final raw in row['media'] as List)
          if (raw is List &&
              raw.isNotEmpty &&
              raw.first == 'imeta' &&
              raw.whereType<String>().any(
                (field) =>
                    field.startsWith('url ') &&
                    content.contains('](${field.substring(4)})'),
              ))
            raw,
        ...mediaTags,
      ],
      'agent': keys.firstOrNull ?? row['agent'],
      'agents': keys.toList(),
      'implicit': ComposerSendOrigin.implicitAgents ?? row['implicit'],
    };
    await replaceEditor(row, replacement, slot);
    if (mounted &&
        (!ref.read(followUpBehavior) || identical(nextForAgent, replacement)) &&
        (mentions.isNotEmpty || widget.agent == replacement['agent']) &&
        rows.contains(replacement)) {
      await deliver(replacement);
    }
  }

  Widget build(BuildContext context) {
    final observeActivity = ref.watch(followUpBehavior) || rows.isNotEmpty;
    if (!observeActivity) {
      for (final timer in leases.values) {
        timer.cancel();
      }
      leases.clear();
      _history.clear();
      activityByAgent.clear();
    } else {
      final watched = {
        ?widget.agent,
        ...widget.agents,
        ...rows.expand(targets),
      };
      _history.removeWhere((key, _) => !watched.contains(key));
      // Records compare by value, so unrelated streaming frames do not
      // rebuild the queue or its composer.
      for (final key in watched) {
        final activity = ref.watch(
          observerRelayProvider.select((state) {
            var started = 0, finished = 0;
            // The observer stores frames in chronological order.
            final frames = state.framesByAgent[key] ?? const <ObserverFrame>[];
            final previous = _history[key];
            if (previous != null &&
                previous.$1 == widget.channelId &&
                identical(previous.$2, frames)) {
              return previous.$3;
            }
            for (final frame in frames.reversed) {
              if (frame.channelId != widget.channelId ||
                  (frame.kind != 'turn_started' &&
                      frame.kind != 'turn_liveness' &&
                      frame.kind != 'turn_completed')) {
                continue;
              }
              if (frame.kind == 'turn_completed'
                  ? finished != 0
                  : started != 0) {
                continue;
              }
              final time =
                  DateTime.tryParse(frame.timestamp)?.millisecondsSinceEpoch ??
                  0;
              if (frame.kind == 'turn_completed') {
                finished = time;
              } else {
                started = time;
              }
              if (started != 0 && finished != 0) break;
            }
            _history[key] = (widget.channelId, frames, (started, finished));
            return (started, finished);
          }),
        );
        if (activity == (0, 0) || activityByAgent[key] == activity) continue;
        activityByAgent[key] = activity;
        if (activity.$1 > activity.$2) {
          holdForActivity(heartbeatGrace, [key]);
        } else {
          leases.remove(key)?.cancel();
          scheduleMicrotask(store.wakeOutbox);
        }
      }
    }
    surfaceKeys.removeWhere((row, _) => !rows.contains(row));
    scheduleDelivery();
    final queue = rows.isEmpty
        ? null
        : Semantics(
            label: 'Queued follow-ups',
            container: true,
            explicitChildNodes: true,
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .35,
              ),
              child: ListView(
                primary: false,
                physics: const ClampingScrollPhysics(),
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                children: [
                  if (error != null)
                    Text(
                      error!,
                      style: TextStyle(
                        color: Theme.of(context).colorScheme.error,
                      ),
                    ),
                  for (final row in rows)
                    if (!identical(departing, row) || !inserted)
                      QueuedFollowUpRow(
                        key: ObjectKey(row),
                        surfaceKey: rowKey(row),
                        departing: identical(departing, row),
                        text: (row['text'] as String).isEmpty
                            ? 'Attachment'
                            : row['text'] as String,
                        sendAgain: row['unconfirmed'] == true,
                        status: store.submitting.contains(row)
                            ? 'Saving…'
                            : row['held'] == true
                            ? 'On hold · Edit to send'
                            : row['unconfirmed'] == true
                            ? 'Possibly sent. Check the chat before sending again.'
                            : (row['sending'] == true ||
                                      row['signed'] != null) &&
                                  !identical(departing, row)
                            ? 'Check the chat before retrying'
                            : null,
                        edit:
                            store.submitting.contains(row) ||
                                sending ||
                                store.preparingEdit ||
                                store.replacements.isNotEmpty ||
                                editing != null ||
                                row['signed'] != null ||
                                row['sending'] == true
                            ? null
                            : () async {
                                if (store.preparingEdit ||
                                    store.submitting.contains(row) ||
                                    store.replacements.isNotEmpty ||
                                    sending ||
                                    !rows.contains(row)) {
                                  return;
                                }
                                store.preparingEdit = true;
                                store.changed();
                                final sources = rows.toList();
                                try {
                                  await prepareQueueNames(sources);
                                } catch (_) {
                                  error =
                                      'Couldn’t load queued names. Try again.';
                                  return;
                                } finally {
                                  store.preparingEdit = false;
                                  store.changed();
                                }
                                if (!mounted ||
                                    !rows.contains(row) ||
                                    editing != null ||
                                    sending) {
                                  return;
                                }
                                setState(() {
                                  final position = rows.indexOf(row);
                                  removeRow(row);
                                  editing = {
                                    ...row,
                                    'reserved': targets(row).toList(),
                                    'position': position,
                                    'text': row['editText'] ?? row['text'],
                                  };
                                  rememberQueueNames(editing!, sources);
                                  error = null;
                                });
                                await save();
                              },
                        remove: store.submitting.contains(row) || sending
                            ? null
                            : () async {
                                if (sending || !rows.contains(row)) return;
                                error = null;
                                await store.cancelRow(row);
                                if (mounted) scheduleDelivery();
                              },
                        send:
                            store.submitting.contains(row) ||
                                store.preparingEdit ||
                                row['held'] == true ||
                                sending ||
                                !widget.connected
                            ? null
                            : () => deliver(row),
                      ),
                ],
              ),
            ),
          );
    final destination = widget;
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (rows.isEmpty && error != null) Text(error!),
        if (store.restoreFailed)
          TextButton(
            onPressed: () async {
              try {
                await store.ensureReady();
              } catch (_) {
                // The store retains the failure and retry action.
              }
            },
            child: const Text('Retry loading queued messages'),
          ),
        Flexible(
          flex: editing == null ? 1 : 0,
          child: TickerMode(
            enabled: editing == null,
            child: Offstage(
              offstage: editing != null,
              child: widget.composer(
                (content, mentions, {mediaTags = const []}) => submit(
                  destination,
                  content,
                  mentions,
                  mediaTags: mediaTags,
                ),
                null,
                editing == null ? queue : null,
              ),
            ),
          ),
        ),
        if (editing case final row?
            when identical(store.views.lastOrNull, this))
          Flexible(
            child: widget.composer(
              saveEdit,
              row['text'] as String,
              Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (queue != null) Flexible(child: queue),
                  KeepQueuedButton(
                    onPressed:
                        store.submitting.contains(row) ||
                            row['resolving'] == true
                        ? null
                        : () => keepQueued(row),
                  ),
                ],
              ),
              (value) {
                if (identical(editing, row) && row['text'] != value) {
                  row['text'] = value;
                  unawaited(
                    save().catchError((Object _) {
                      store.failEdit(
                        row,
                        'Couldn’t save this edit. Keep this chat open and retry.',
                      );
                    }),
                  );
                }
              },
              () async {
                if (!identical(editing, row) ||
                    (row['text'] as String).trim().isNotEmpty) {
                  return;
                }
                await store.cancelRow(row);
              },
            ),
          ),
      ],
    );
  }
}

// A held edit no longer has a composer to refresh its preview. Check the
// directory again before dispatch, including longer names missing from a
// partial channel roster. These keys never become delivery instructions.
class QueueNames {
  static bool missingName(String key, String label) =>
      label.trim().isEmpty ||
      label == key ||
      (key.length > 12 &&
          label == '${key.substring(0, 8)}…${key.substring(key.length - 4)}');

  QueueNames(
    Iterable<(String, String)> names, {
    required this.loading,
    Iterable<(String, String)> aliases = const [],
  }) {
    for (final (key, label) in names) {
      if (missingName(key, label)) {
        missing.add(key);
        continue;
      }
      known.add(key);
      (byName[foldMentionLabel(label.trim())] ??= {}).add(key);
    }
    memberLabels = byName.keys.toList();
    for (final (key, label) in aliases) {
      if (known.contains(key) || label.trim().isEmpty) continue;
      aliasLabels.add(foldMentionLabel(label.trim()));
      (byName[foldMentionLabel(label.trim())] ??= {}).add(key);
    }
  }
  final known = <String>{};
  final missing = <String>{};
  final bool loading;
  final byName = <String, Set<String>>{};
  late final List<String> memberLabels;
  final aliasLabels = <String>{};
  late final lookup = _QueueLookup(memberLabels, aliasLabels);
  final _pending = Expando<_QueueParse>();
  Set<String> unlocated(QueueRow row) {
    final parsed = _pending[row];
    return parsed != null && parsed.text == row['text']
        ? parsed.unlocated
        : const {};
  }

  Set<int> excluded(QueueRow row) => _pending[row]?.excluded ?? const {};
  Set<String>? forRow(
    QueueRow row, {
    VoidCallback? onReady,
    bool editing = false,
  }) {
    final text = row['text'] as String;
    if (!hasQueueMention(text)) return {};
    if (loading &&
        '@'.allMatches(text).any((m) => opensMentionAt(text, m.start))) {
      return null;
    }
    final ranges = row['reservedRanges'];
    final bindings = row['bindings'];
    final cached = _pending[row];
    if (cached != null &&
        cached.text == text &&
        identical(cached.bindings, bindings) &&
        identical(cached.ranges, ranges)) {
      return cached.keys;
    }
    final ends = <int, int>{};
    for (final m in queueMentions(row)) {
      if ((ends[m.start] ?? 0) < m.end) ends[m.start] = m.end;
    }
    final parse = _QueueParse(text, ranges, bindings);
    _pending[row] = parse;
    final remembered = <String, Set<String>>{};
    for (final entry in (row['queueLabels'] as Map? ?? const {}).entries) {
      if (!missing.contains(entry.key) || known.contains(entry.key)) continue;
      (remembered[foldMentionLabel(entry.value as String)] ??= {}).add(
        entry.key as String,
      );
    }
    final picked = <int, int>{
      for (final b in bindings as List? ?? const [])
        if (ends[b['start']] == b['end']) b['start'] as int: b['end'] as int,
    };
    final input = (text, ends, remembered.keys.toList(), picked);
    Set<String> keys(_QueueResult result) {
      final prefixes = {
        for (final prefix in result.partial)
          prefix.split(RegExp(r'[ \t]')).first,
      };
      final legacy = row['legacyPrefixes'] as Map? ?? const {};
      final sources = row['legacySources'] as List? ?? const [];
      final located = {
        for (final keys in remembered.values) ...keys,
        for (final keys in legacy.values) ...keys as List,
        for (final group in sources) ...group[1] as List,
      };
      final uncertain = missing.difference(known)
        ..removeAll(located.whereType<String>());
      // A stale spelling in a different row cannot exclude a renamed agent.
      if (prefixes.isNotEmpty) parse.unlocated = missing.difference(known);
      // A former typed recipient can return with a different profile name.
      // A remembered multi-word label can also hide a shorter missing name.
      final original =
          (row['mentions'] as List? ?? const []).whereType<String>().toSet()
            ..removeAll(
              (row['implicit'] as List? ?? const []).whereType<String>(),
            );
      final ambiguousFull = result.partial.any(
        (name) => remembered.containsKey(name) && name.contains(' '),
      );
      parse.excluded = result.excluded;
      return {
        for (final label in result.labels) ...{
          ...?byName[label],
          ...?remembered[label],
        },
        if (result.unresolved || ambiguousFull) ...uncertain,
        if ((result.unresolved || prefixes.isNotEmpty) && row['agent'] != null)
          ...original.intersection(missing).difference(known),
        if (result.unresolved || prefixes.isNotEmpty)
          for (final key in {
            for (final prefix in prefixes) ...?legacy[prefix] as List?,
            for (final group in sources)
              if ((group[0] as List).any(prefixes.contains))
                ...group[1] as List,
            if (result.unresolved) ...located,
          })
            if (missing.contains(key) &&
                !known.contains(key) &&
                !(row['queueLabels'] as Map? ?? const {}).containsKey(key))
              key as String,
      };
    }

    if (text.length <= 1024 &&
        (text.length < 256 || !text.contains(RegExp(r'`|~~~|\]|://')))) {
      return parse.keys = keys(lookup.parse(input));
    }
    void enqueue() {
      if (_disposed || !identical(_pending[row], parse)) return;
      if (_batch.isEmpty) scheduleMicrotask(_flush);
      _batch.add((
        input,
        (result) {
          if (_disposed || !identical(_pending[row], parse)) return;
          parse.keys = keys(result);
          onReady?.call();
        },
      ));
    }

    if (editing) {
      _debounce?.cancel();
      _debounce = Timer(const Duration(milliseconds: 50), enqueue);
    } else {
      enqueue();
    }
    return null;
  }

  bool _disposed = false;
  Timer? _debounce;
  final _batch = <(_QueueInput, void Function(_QueueResult))>[];
  void dispose() {
    _disposed = true;
    _debounce?.cancel();
    _batch.clear();
  }

  Future<void> _flush() async {
    if (_disposed || _batch.isEmpty) return;
    final work = _batch.toList();
    _batch.clear();
    final results = await compute(_parseQueueNames, (
      memberLabels,
      aliasLabels,
      [for (final job in work) job.$1],
    ));
    for (final (i, result) in results.indexed) {
      work[i].$2(result);
    }
  }
}

class _QueueParse {
  _QueueParse(this.text, this.ranges, this.bindings);
  final Object? bindings;
  final String text;
  final Object? ranges;
  Set<String>? keys;
  Set<String> unlocated = const {};
  Set<int> excluded = const {};
}

typedef _QueueInput = (String, Map<int, int>, List<String>, Map<int, int>);
typedef _QueueResult = ({
  Set<String> labels,
  bool unresolved,
  Set<String> partial,
  Set<int> excluded,
});

// Match inventory separately so a longer alias cannot mask Send's
// channel member match or resolve a missing profile on its behalf.
class _QueueLookup {
  _QueueLookup(List<String> names, Set<String> inventory)
    : members = MentionLabelIndex(names),
      aliases = inventory.isEmpty ? null : MentionLabelIndex(inventory);

  final MentionLabelIndex members;
  final MentionLabelIndex? aliases;

  _QueueResult parse(_QueueInput input) {
    final (text, ends, labels, picked) = input;
    return queueProseNames(text, members, ends, aliases, labels, picked);
  }
}

List<_QueueResult> _parseQueueNames(
  (List<String>, Set<String>, List<_QueueInput>) input,
) {
  final lookup = _QueueLookup(input.$1, input.$2);
  return [for (final item in input.$3) lookup.parse(item)];
}
