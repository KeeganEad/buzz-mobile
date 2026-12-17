import 'dart:async';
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

class _QueueView {
  _QueueView(this.context, this.ref, this.store, this.widget) {
    store.views.add(this);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && store.views.length > 1 && editing != null) store.changed();
    });
    if (rows.isNotEmpty) {
      holdForActivity(typingGrace);
    } else if (store.path != null) {
      unawaited(
        store.ready.then((_) {
          if (mounted && rows.isNotEmpty && activityByAgent.isEmpty) {
            holdForActivity(typingGrace);
          }
        }, onError: (Object _) {}),
      );
    }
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
  bool get sending => store.delivering != null;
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
    final retained = <String>{};
    for (final m in queueMentions(row)) {
      if (!excluded.contains(m.start)) retained.add(m.pubkey);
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
    return keys..addAll(extra);
  }

  bool partialHold(_Row row) =>
      (identical(row, editing) || row['held'] == true) &&
      (widget.queueNames?.hasPartial(row) ?? false);

  bool missingProfile(String key) {
    final names = widget.queueNames;
    return names != null &&
        names.missing.contains(key) &&
        !names.known.contains(key);
  }

  bool overlaps(Set<String> keys) => scheduled.any(
    (row) =>
        (reservations(row)?.any(keys.contains) ?? true) ||
        (partialHold(row) && keys.any(missingProfile)),
  );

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
    if (widget.agent != oldWidget.agent ||
        (!oldWidget.connected && widget.connected)) {
      activityByAgent.clear();
      holdForActivity(typingGrace);
    }
  }

  _Row? get nextForAgent {
    final earlier = <String>{};
    var pending = false;
    var partial = false;
    for (final row in scheduled) {
      final keys = reservations(row);
      if (keys == null) {
        // Start all pending holds in this pass so the worker sees one batch.
        pending = true;
        continue;
      }
      if (pending) continue;
      final held =
          identical(row, editing) ||
          row['held'] == true ||
          row['unconfirmed'] == true ||
          (row['sending'] == true && row['signed'] == null);
      // A toolbar pick has no typed spelling to compare with an earlier
      // partial name. Its inventory alias need not be its member name.
      final toolbar = row['implicit'] as List? ?? const [];
      final uncertain =
          partial &&
          keys.any(
            (key) =>
                missingProfile(key) &&
                (toolbar.contains(key) ||
                    !(row['text'] as String).contains('@')),
          );
      if (!held &&
          !uncertain &&
          canRoute(row) &&
          !blocked(keys) &&
          !keys.any(earlier.contains)) {
        return row;
      }
      partial = partial || partialHold(row);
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
    if (ref.read(followUpBehavior)) await store.ready;
    final keys = recipients(destination, mentions);
    if (!ref.read(followUpBehavior) ||
        keys.isEmpty ||
        (!blocked(keys) && !overlaps(keys))) {
      holdForActivity(typingGrace, keys);
      await destination.send(content, mentions, mediaTags: mediaTags);
      return;
    }
    final row = <String, dynamic>{
      ...draftFields(content),
      'text': content,
      'mentions': mentions,
      'media': mediaTags,
      'agent': keys.first,
      'agents': keys.toList(),
      'implicit':
          ComposerSendOrigin.implicitAgents ??
          [if (mentions.isEmpty) keys.first],
    };
    setState(() => rows.add(row));
    try {
      await save();
    } catch (_) {
      removeRow(row);
      store.changed();
      rethrow;
    }
  }

  Future<void> deliver(_Row row, {bool automatic = false}) async {
    if (sending || !rows.contains(row) || !widget.connected) return;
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
      if (!mounted || !canRoute(row) || (automatic && blocked(targets(row)))) {
        return;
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

  Future<void> keepQueued(_Row row) async {
    if (!identical(editing, row) || row['resolving'] == true) return;
    final held = {...row, 'held': true}..remove('editText');
    final index = (held.remove('position') as int? ?? 0).clamp(0, rows.length);
    rows.insert(index, held);
    editing = null;
    try {
      await save();
    } catch (_) {
      rows.remove(held);
      editing ??= row;
      error = 'Couldn’t save this edit. Try again.';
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
    final keys = mentions.isEmpty ? targets(row) : recipients(widget, mentions);
    final slot = editSlot;
    final replacement = <String, dynamic>{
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
    // Commit both sides of the edit in one index update.
    rows.insert(slot, replacement);
    final submittedDraft = ComposerSendOrigin.draft;
    if (submittedDraft == null || submittedDraft.text == row['text']) {
      editing = null;
    }
    try {
      await save();
    } catch (_) {
      rows.remove(replacement);
      editing ??= row;
      store.changed();
      rethrow;
    }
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
                        status: row['held'] == true
                            ? 'On hold · Edit to send'
                            : row['unconfirmed'] == true
                            ? 'Possibly sent. Check the chat before sending again.'
                            : (row['sending'] == true ||
                                      row['signed'] != null) &&
                                  !identical(departing, row)
                            ? 'Check the chat before retrying'
                            : null,
                        edit:
                            sending ||
                                editing != null ||
                                row['signed'] != null ||
                                row['sending'] == true
                            ? null
                            : () async {
                                setState(() {
                                  final position = rows.indexOf(row);
                                  removeRow(row);
                                  editing = {
                                    ...row,
                                    'reserved': targets(row).toList(),
                                    'position': position,
                                    'text': row['editText'] ?? row['text'],
                                  };
                                  rememberQueueNames(editing!, [...rows, row]);
                                  error = null;
                                });
                                await save();
                              },
                        remove: sending
                            ? null
                            : () async {
                                setState(() {
                                  removeRow(row);
                                  error = null;
                                });
                                await save();
                                scheduleDelivery();
                              },
                        send:
                            row['held'] == true || sending || !widget.connected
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
                    onPressed: row['resolving'] == true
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
                      store.error =
                          'Couldn’t save this edit. Keep this chat open and retry.';
                      store.changed();
                    }),
                  );
                }
              },
              () async {
                if (!identical(editing, row) ||
                    (row['text'] as String).trim().isNotEmpty) {
                  return;
                }
                editing = null;
                try {
                  await save();
                } catch (_) {
                  editing ??= row;
                  error = 'Couldn’t remove queued message. Try again.';
                  store.changed();
                }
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
  QueueNames(
    Iterable<(String, String)> names, {
    required this.loading,
    Iterable<(String, String)> aliases = const [],
  }) {
    for (final (key, label) in names) {
      if (label.trim().isEmpty ||
          label == key ||
          (key.length > 12 &&
              label ==
                  '${key.substring(0, 8)}…${key.substring(key.length - 4)}')) {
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
  bool hasPartial(QueueRow row) {
    final parsed = _pending[row];
    return parsed != null && parsed.text == row['text'] && parsed.partial;
  }

  Set<int> excluded(QueueRow row) => _pending[row]?.excluded ?? const {};
  Set<String>? forRow(
    QueueRow row, {
    VoidCallback? onReady,
    bool editing = false,
  }) {
    final text = row['text'] as String;
    if (!text.contains('@')) return {};
    if (loading &&
        '@'.allMatches(text).any((m) => opensMentionAt(text, m.start))) {
      return null;
    }
    final ranges = row['reservedRanges'];
    final cached = _pending[row];
    if (cached != null &&
        cached.text == text &&
        identical(cached.ranges, ranges)) {
      return cached.keys;
    }
    final ends = <int, int>{};
    for (final m in queueMentions(row)) {
      if ((ends[m.start] ?? 0) < m.end) ends[m.start] = m.end;
    }
    final parse = _QueueParse(text, ranges);
    _pending[row] = parse;
    final remembered = <String, Set<String>>{};
    for (final entry in (row['queueLabels'] as Map? ?? const {}).entries) {
      if (!missing.contains(entry.key) || known.contains(entry.key)) continue;
      (remembered[foldMentionLabel(entry.value as String)] ??= {}).add(
        entry.key as String,
      );
    }
    final input = (text, ends, remembered.keys.toList());
    Set<String> keys(_QueueResult result) {
      bool possiblePrefix(String key) {
        final previous = (row['queueLabels'] as Map?)?[key] as String?;
        if (previous == null) return true;
        final label = foldMentionLabel(previous);
        return result.partial.any(
          (prefix) => label.length > prefix.length && label.startsWith(prefix),
        );
      }

      final legacy = row['legacyPrefixes'] as Map?;
      final whitespace = RegExp(r'[ \t]');
      parse.partial = result.partial.isNotEmpty;
      parse.excluded = result.excluded;
      return {
        for (final label in result.labels) ...{
          ...?byName[label],
          ...?remembered[label],
        },
        if (result.unresolved)
          ...missing.difference(known)
        else if (result.partial.isNotEmpty)
          for (final key in {
            ...row['mentions'] as List? ?? const [],
            for (final prefix in result.partial)
              ...?legacy?[prefix.split(whitespace).first] as List?,
          })
            if (missing.contains(key) &&
                !known.contains(key) &&
                possiblePrefix(key as String))
              key,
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
  _QueueParse(this.text, this.ranges);
  final String text;
  final Object? ranges;
  Set<String>? keys;
  bool partial = false;
  Set<int> excluded = const {};
}

typedef _QueueInput = (String, Map<int, int>, List<String>);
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
    final (text, ends, labels) = input;
    final remembered = labels.isEmpty ? null : MentionLabelIndex(labels);
    return queueProseNames(text, members, ends, aliases, remembered);
  }
}

List<_QueueResult> _parseQueueNames(
  (List<String>, Set<String>, List<_QueueInput>) input,
) {
  final lookup = _QueueLookup(input.$1, input.$2);
  return [for (final item in input.$3) lookup.parse(item)];
}
