part of '../compose_bar.dart';

/// An agent the composer can address in a chat alone with agents (Solo).
class ComposerAudienceAgent {
  const ComposerAudienceAgent({
    required this.pubkey,
    required this.label,
    this.avatarUrl,
  });
  final String pubkey;
  final String label;
  final String? avatarUrl;
}

/// Who a Solo draft goes to, held apart from its text: the chat's agents and
/// the ones the toolbar addresses. Typed tags still count (see
/// [soloAudience]); the composer shows and sends exactly that audience.
class ComposerAudience {
  const ComposerAudience({
    required this.agents,
    required this.toolbar,
    required this.onToolbarChanged,
    this.onQueueAudience,
    this.savedQueueEnds,
    this.loading = false,
  });

  /// The agents the picker offers, in display order.
  final List<ComposerAudienceAgent> agents;

  /// The toolbar's agents, in order.
  final List<String> toolbar;
  final bool loading;
  final Map<int, int> Function()? savedQueueEnds;
  final ValueChanged<List<String>> onToolbarChanged;

  /// Reserve all resolved recipients, including tags outside the picker.
  /// Null means a long draft is still being parsed.
  final void Function(
    List<String>? recipients,
    List<ComposeDraftMention> typed,
    Set<int> unresolved,
    List<TextRange> code,
  )?
  onQueueAudience;
}

/// Solo's recipient rule, matching desktop: a draft that opens with a tag is
/// for the agents it tags; a tag further in joins the toolbar's agents.
///
/// [typed] are the notifying tags in the draft with where each starts.
({bool opensWithTag, List<String> recipients}) soloAudience(
  String text,
  List<({int start, String pubkey})> typed,
  List<String> toolbar,
) {
  final first = typed.fold<({int start, String pubkey})?>(
    null,
    (earliest, tag) =>
        earliest == null || tag.start < earliest.start ? tag : earliest,
  );
  final opensWithTag =
      first != null &&
      first.start <= text.length &&
      text.substring(0, first.start).trim().isEmpty;
  return (
    opensWithTag: opensWithTag,
    recipients: <String>{
      if (!opensWithTag) ...toolbar,
      for (final tag in typed) tag.pubkey,
    }.toList(),
  );
}

typedef _ResolvedMentions = ({
  List<MentionCandidate> recipients,
  Map<int, int> nameEnds,
  List<({int start, String pubkey})> placed,
});

typedef _Preview = ({
  List<_ComposerMention> tags,
  _ResolvedMentions? result,
  Set<int> unresolved,
  List<TextRange> code,
});
// Check whole saved names even when the roster cannot supply their ends.
// For unknown names keep the token’s case and leave Markdown delimiters intact.
Set<int> _unresolvedOpeners(
  String text,
  Set<int> resolved,
  Map<int, int> saved,
  List<TextRange> code,
) {
  final candidates = <MentionRange>[];
  var cursor = 0, consumed = 0;
  for (final match in '@'.allMatches(text)) {
    final start = match.start;
    if (start < consumed ||
        match.end == text.length ||
        text[match.end].trim().isEmpty ||
        !opensMentionAt(text, start)) {
      continue;
    }
    final end = saved[start] ?? match.end;
    if (end > text.length || end <= start) continue;
    consumed = end;
    if (resolved.contains(start)) continue;
    while (cursor < code.length && code[cursor].end <= start) {
      cursor++;
    }
    if (cursor < code.length &&
        code[cursor].start < start &&
        end < code[cursor].end) {
      continue;
    }
    candidates.add((start: start, end: end));
  }
  // Mark whole names consistently in references and their definitions.
  // The case of the original label matters to Send's Markdown parser.
  if (candidates.isEmpty) return {};
  if (!text.contains(RegExp(r'`|~~~|\]|://'))) {
    return {for (final m in candidates) m.start};
  }
  final labels = {
    for (final candidate in candidates)
      if (candidate.end > candidate.start + 1)
        text.substring(candidate.start + 1, candidate.end),
  };
  final ends = {
    for (final m in mentionOccurrences(text, labels)) m.start: m.end,
    ...saved,
  };
  final marks = <MentionRange>[];
  var next = 0;
  var closing = -1;
  var scan = 0;
  var reference = false;
  final token = RegExp(r'[\p{L}\p{N}_+.-]+', unicode: true);
  for (final m in '@'.allMatches(text)) {
    if (m.start < next) continue;
    // Even without a cached label, preserve the case of an entire
    // reference label so distinct spellings get distinct Markdown marks.
    while (scan < m.start) {
      final char = text[scan++];
      if (char == '[' || char == ']') reference = char == '[';
    }
    if (reference && closing < m.start) {
      closing = text.indexOf(']', m.end);
      if (closing < 0) closing = text.length;
    }
    final fallback = reference && closing > m.end && closing < text.length
        ? closing
        : token.matchAsPrefix(text, m.end)?.end ?? m.end;
    next = (reference ? fallback : ends[m.start] ?? fallback).clamp(
      m.end,
      text.length,
    );
    marks.add((start: m.start, end: next));
  }
  final excluded = mentionsInsideMarkdownLinks(text, marks);
  final literal = {for (final i in excluded) marks[i].start};
  return {
    for (final m in candidates)
      if (!literal.contains(m.start)) m.start,
  };
}

/// Reconstruct a saved editor with Send's chip, Markdown and longest-name rules.
/// Runs off the UI isolate for closed conversations.
Set<String> recoveredSoloRecipients(
  (String, List, List<String>, List<MentionCandidate>) input, {
  bool bindingsOnly = false,
}) {
  final (text, bindings, toolbar, candidates) = input;
  final controller = _MarkdownEditingController();
  try {
    controller.replaceDraft(
      TextEditingValue(text: text),
      mentions: [
        for (final raw in bindings)
          if (ComposeDraftMention.fromJson(raw, text) case final binding?)
            _ComposerMention.restored(binding, text),
      ],
    );
    if (bindingsOnly) {
      final fixed = {
        for (final chip in controller.mentions)
          if (!chip.legacy) chip.start: chip.end,
      };
      if (fixed.length != bindings.length ||
          _unresolvedOpeners(
            text,
            fixed.keys.toSet(),
            fixed,
            controller._styledCodeRanges(text),
          ).isNotEmpty) {
        throw const FormatException('Queued name needs a complete roster');
      }
    }
    final members = _MemberMentions(bindingsOnly ? const [] : candidates);
    controller.settleLegacyMentions(() => members, complete: true);
    final preview = _previewAudience(
      (text, controller.mentions, false, members),
      {},
      reserveAmbiguous: true,
    );
    if (preview.result == null) {
      throw const FormatException('Unresolved queued recipients');
    }
    return soloAudience(
      text,
      _typedTags(preview.tags),
      toolbar,
    ).recipients.toSet();
  } finally {
    controller.dispose();
  }
}

typedef _PreviewInput = (String, List<_ComposerMention>, bool, _MemberMentions);
_Preview _previewAudience(
  _PreviewInput input,
  Map<int, int> saved, {
  bool reserveAmbiguous = false,
}) {
  final (text, chips, invalid, roster) = input;
  // A saved range may outlive the cached roster. Classify its Markdown
  // independently, using the same parse as Send and the preview worker.
  List<TextRange> parseCode() {
    if (!text.contains('`')) return const [];
    final editor = _MarkdownEditingController();
    try {
      return editor._styledCodeRanges(text);
    } finally {
      editor.dispose();
    }
  }

  late final code = parseCode();

  try {
    final result = _resolveComposerMentions(
      text,
      chips,
      mentionsInvalid: invalid,
      members: roster,
      reserveAmbiguous: reserveAmbiguous,
      restoredCandidates: [for (final chip in chips) chip.candidate],
      code: () => code,
    );
    // Send records matched names before excluding code, links and invalid
    // boundaries. Those known literals must not revive a saved reservation.
    final starts = {
      for (final entry in result.nameEnds.entries)
        if (entry.value >= (saved[entry.key] ?? 0)) entry.key,
      for (final chip in chips) chip.start,
    };
    return (
      code: code,
      unresolved: _unresolvedOpeners(text, starts, {
        ...result.nameEnds,
        ...saved,
        for (final chip in chips) chip.start: chip.end,
      }, code),
      result: result,
      tags: [
        ...chips,
        for (final tag in result.placed)
          if (!chips.any((m) => m.start == tag.start))
            _ComposerMention(
              start: tag.start,
              end: result.nameEnds[tag.start]!,
              candidate: result.recipients.firstWhere(
                (c) => c.pubkey.toLowerCase() == tag.pubkey,
              ),
            ),
      ],
    );
  } on FormatException {
    // Send reports ambiguous names and invalid saved bindings.
    return (
      tags: chips,
      result: null,
      code: code,
      unresolved: _unresolvedOpeners(
        text,
        {for (final chip in chips) chip.start},
        saved,
        code,
      ),
    );
  }
}

List<({int start, String pubkey})> _typedTags(List<_ComposerMention> tags) => [
  for (final m in tags) (start: m.start, pubkey: m.pubkey),
];

/// Toggles [pubkey] in what the draft addresses, the way the stack shows it.
///
/// While the draft's opening tags decide, a toggle edits those tags. Otherwise
/// it edits the toolbar, and removing an agent also removes its typed tag.
/// The stack always keeps an agent to address: the last one can't go.
Future<void> _toggleAudienceAgent({
  required _MarkdownEditingController controller,
  required ComposerAudience audience,
  required String pubkey,
  required List<_ComposerMention> tags,
}) async {
  final agentKeys = {for (final a in audience.agents) a.pubkey};

  final typed = _typedTags(tags);
  final now = soloAudience(controller.text, typed, audience.toolbar);
  final shownAgents = now.recipients.where(agentKeys.contains).toList();
  final selected = shownAgents.contains(pubkey);
  if (selected && shownAgents.length == 1) return;
  final agent = audience.agents.where((a) => a.pubkey == pubkey).firstOrNull;
  if (!selected) {
    if (agent == null) return;
    if (now.opensWithTag) {
      // Joins the opening tags, so the tags keep deciding.
      await _insertAudienceTag(controller, agent);
    } else {
      audience.onToolbarChanged([
        ...audience.toolbar.where(agentKeys.contains),
        pubkey,
      ]);
    }
    return;
  }
  final shown = shownAgents.where((key) => key != pubkey).toList();
  var remaining = tags;
  if (typed.any((tag) => tag.pubkey == pubkey)) {
    final updated = await _removeAudienceTags(controller, pubkey, tags);
    if (updated == null) return;
    remaining = updated;
  }
  // Whatever the text says now, the draft goes to what the stack showed, less
  // this agent: once no tag opens the text, the toolbar holds the rest.
  final after = soloAudience(controller.text, _typedTags(remaining), const []);
  if (!after.opensWithTag || audience.toolbar.contains(pubkey)) {
    final typedLeft = after.recipients.toSet();
    audience.onToolbarChanged(
      after.opensWithTag
          ? audience.toolbar.where((key) => key != pubkey).toList()
          : shown.where((key) => !typedLeft.contains(key)).toList(),
    );
  }
}

Future<void> _insertAudienceTag(
  _MarkdownEditingController controller,
  ComposerAudienceAgent agent,
) async {
  final insert = '@${agent.label} ';
  final text = insert + controller.text;
  final selection = controller.selection;
  await _replaceAudienceDraft(
    controller,
    TextEditingValue(
      text: text,
      selection: selection.isValid
          ? TextSelection(
              baseOffset: selection.baseOffset + insert.length,
              extentOffset: selection.extentOffset + insert.length,
            )
          : TextSelection.collapsed(offset: text.length),
    ),
    mentions: [
      _ComposerMention(
        start: 0,
        end: 1 + agent.label.length,
        candidate: MentionCandidate(
          pubkey: agent.pubkey,
          displayName: agent.label,
          avatarUrl: agent.avatarUrl,
          isAgent: true,
          isMember: true,
        ),
      ),
      for (final m in controller.bindings)
        _ComposerMention(
          start: m.start + insert.length,
          end: m.end + insert.length,
          candidate: m.candidate,
          legacy: m.legacy,
        ),
    ],
  );
}

Future<List<_ComposerMention>?> _removeAudienceTags(
  _MarkdownEditingController controller,
  String pubkey,
  List<_ComposerMention> tags,
) async {
  final original = controller.text;
  final edited = StringBuffer();
  var cursor = 0;
  var caret = controller.selection.isValid
      ? controller.selection.extentOffset
      : original.length;
  final kept = <_ComposerMention>[];
  final remaining = <_ComposerMention>[];
  final live = {for (final tag in tags) tag.start};
  final bound = {for (final tag in controller.bindings) tag.start};
  final cuts = <TextRange>[];
  var shift = 0;
  for (final m in [
    ...controller.bindings,
    for (final tag in tags)
      if (!bound.contains(tag.start)) tag,
  ]..sort((a, b) => a.start.compareTo(b.start))) {
    final start = m.start - shift;
    final end = m.end - shift;
    if (m.pubkey != pubkey || !live.contains(m.start)) {
      final shifted = _ComposerMention(
        start: start,
        end: end,
        candidate: m.candidate,
        legacy: m.legacy,
      );
      if (bound.contains(m.start)) kept.add(shifted);
      if (live.contains(m.start)) remaining.add(shifted);
      continue;
    }
    // Copy each retained span once. Cuts use original offsets, while
    // the caret and surviving bindings track the shortened draft.
    final until = m.end < original.length && original[m.end] == ' '
        ? m.end + 1
        : m.end;
    edited.write(original.substring(cursor, m.start));
    cursor = until;
    cuts.add(TextRange(start: m.start, end: until));
    final cut = until - shift;
    final removed = until - m.start;
    if (caret >= cut) {
      caret -= removed;
    } else if (caret > start) {
      caret = start;
    }
    shift += removed;
  }
  edited.write(original.substring(cursor));
  final text = edited.toString();
  if (!await _replaceAudienceDraft(
    controller,
    TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: caret.clamp(0, text.length)),
    ),
    mentions: kept,
    cuts: cuts,
  )) {
    return null;
  }
  return remaining;
}

/// The agents the stack shows for the draft as it stands.
List<String> _audienceSelected(
  _MarkdownEditingController controller,
  ComposerAudience audience,
  List<_ComposerMention> tags,
) {
  final agents = {for (final a in audience.agents) a.pubkey};
  return soloAudience(
    controller.text,
    _typedTags(tags),
    audience.toolbar,
  ).recipients.where(agents.contains).toList();
}

/// The send's recipients: [outgoing] are the tags that still notify after the
/// mention checks; [typed] are the tags captured with the draft.
List<String> _audienceRecipients(
  String draft,
  List<({int start, String pubkey})> typed,
  List<String> outgoing,
  List<String> toolbar,
) {
  // A declined opening mention still overrides the toolbar.
  final route = soloAudience(draft, typed, toolbar);
  return <String>{if (!route.opensWithTag) ...toolbar, ...outgoing}.toList();
}

(ValueNotifier<bool>, ObjectRef<ComposerAudience?>) _useAudienceState(
  ComposerAudience? audience,
) => (useState(false), useRef(audience)..value = audience);

// Case-fold representatives are isolate-local. Rebuild the index from
// raw names in the worker that also folds the text.
_Preview _workerPreview(
  (String, List<_ComposerMention>, bool, List<MentionCandidate>, Map<int, int>)
  data,
) => _previewAudience((
  data.$1,
  data.$2,
  data.$3,
  _MemberMentions(data.$4),
), data.$5);

Future<_Preview>? _useDeferredPreview(
  _PreviewInput? input,
  Map<int, int> saved,
) {
  final running = useRef<Future<void>?>(null);
  final job = useMemoized(() => input == null ? null : Completer<_Preview>(), [
    input,
  ]);
  useEffect(() {
    if (job == null || input == null) return null;
    var current = true;
    final timer = Timer(const Duration(milliseconds: 60), () async {
      // Coalesce input during a parse. Only the newest revision starts.
      await running.value;
      if (!current) return;
      final (text, chips, invalid, roster) = input;
      if (text.length <= 1024) {
        job.complete(Future.sync(() => _previewAudience(input, saved)));
        return;
      }
      final work = compute(_workerPreview, (
        text,
        chips,
        invalid,
        roster.candidates,
        saved,
      ));
      running.value = work.then<void>((_) {}, onError: (Object _) {});
      job.complete(work);
    });
    return () {
      current = false;
      timer.cancel();
      if (!job.isCompleted) {
        job.complete((
          tags: const <_ComposerMention>[],
          result: null,
          code: const <TextRange>[],
          unresolved: const <int>{},
        ));
      }
    };
  }, [job]);
  return job?.future;
}

/// The picker in the chooser's slot and the stack beside the emoji button.
/// A tap on the stack takes the slot
/// from whatever tag, channel or emoji query holds it; the next change to the
/// query hands the slot back.
(Widget?, ({Widget stack, double width})?) _useAudienceControls({
  required ValueNotifier<bool> open,
  required _MemberMentions Function() members,
  required bool reducedMotion,
  required bool enabled,
  required (String?, String?) query,
  required ComposerAudience? audience,
  required ObjectRef<ComposerAudience?> latest,
  required _MarkdownEditingController controller,
}) {
  final context = useContext();
  final active = TickerMode.valuesOf(context).enabled;
  final queryActive = query.$1 != null || query.$2 != null;
  // The query the picker was opened over, which it keeps covering.
  final cursor = useState<int?>(null);
  final scroll = useScrollController();
  final rowKeys = useMemoized(() => <int, GlobalKey>{});
  useEffect(() {
    if (!open.value) cursor.value = null;
    return null;
  }, [open.value]);
  final coveredQuery = useRef<(String?, String?)?>(null);
  useEffect(() {
    if (!active || (queryActive && open.value && query != coveredQuery.value)) {
      open.value = false;
    }
    return null;
  }, [query, active]);
  final source = useMemoized(() => GlobalKey());
  final center = useRef<Offset?>(null);
  final zoom = useAnimationController(
    duration: const Duration(milliseconds: 320),
    reverseDuration: const Duration(milliseconds: 220),
  );
  final closing = useState(false);
  final show =
      active &&
      audience != null &&
      open.value &&
      !(queryActive && query != coveredQuery.value);
  final animate =
      active && defaultTargetPlatform == TargetPlatform.iOS && !reducedMotion;
  useEffect(() {
    if (!animate || queryActive && !show || audience == null) {
      zoom.value = show ? 1 : 0;
      closing.value = false;
    } else if (show) {
      closing.value = false;
      zoom.forward();
    } else if (!zoom.isDismissed) {
      closing.value = true;
      zoom.reverse().then((_) => closing.value = false);
    }
    return null;
  }, [show, animate, queryActive, audience == null]);
  final roster = audience != null && controller.text.contains('@')
      ? members()
      : null;
  final text = controller.text;
  final chips = controller.mentions;
  final invalid = controller.mentionsInvalid;
  final input = useMemoized(
    () => roster == null ? null : (text, chips, invalid, roster),
    [text, chips, invalid, roster],
  );
  // Picked chips already carry their identity. Plain text without
  // Markdown needs no document parse and can update immediately.
  final defer =
      input != null &&
      (text.length > 1024 ||
          text.contains('`') ||
          text.contains(']') ||
          text.contains('~~~') ||
          text.contains('://'));
  final saved = useMemoized(
    () => audience?.savedQueueEnds?.call() ?? const <int, int>{},
    [input],
  );
  final immediate = useMemoized(
    () => input == null || defer ? null : _previewAudience(input, saved),
    [input, defer],
  );
  final pending = _useDeferredPreview(defer ? input : null, saved);
  final resolved = useFuture(pending, preserveState: false);
  final result = immediate ?? resolved.data;
  final tags = input == null ? chips : result?.tags;
  controller.pendingPreview =
      resolved.connectionState == ConnectionState.waiting ? pending : null;
  controller.preview = input == null ? null : (input, result?.result);
  if (audience == null) return (null, null);
  audience.onQueueAudience?.call(
    tags == null
        ? null
        : soloAudience(text, _typedTags(tags), audience.toolbar).recipients,
    [for (final tag in tags ?? const <_ComposerMention>[]) tag.toDraft()],
    result?.unresolved ?? const <int>{},
    result?.code ?? const <TextRange>[],
  );
  final selected = tags == null
      ? <String>[]
      : _audienceSelected(controller, audience, tags);
  void toggle(String pubkey) async {
    if (controller.changingAudience ||
        tags == null ||
        text != controller.text ||
        chips != controller.mentions ||
        invalid != controller.mentionsInvalid ||
        (roster != null && roster != members())) {
      return;
    }
    final current = latest.value;
    if (current == null || !current.agents.any((a) => a.pubkey == pubkey)) {
      return;
    }
    controller.changingAudience = true;
    try {
      await _toggleAudienceAgent(
        controller: controller,
        audience: current,
        tags: tags,
        pubkey: pubkey,
      );
    } finally {
      controller.changingAudience = false;
    }
  }

  final visible = audience.toolbar
      .where((key) => audience.agents.any((a) => a.pubkey == key))
      .toList();
  final picker = tags == null || !show && !closing.value
      ? null
      : _AudiencePicker(
          key: const ValueKey('audience-picker'),
          scroll: scroll,
          cursor: cursor,
          rowKeys: rowKeys,
          agents: audience.agents,
          selected: selected,
          onToggle: toggle,
          removeUnavailable:
              !audience.loading &&
                  visible.isNotEmpty &&
                  visible.length < audience.toolbar.length
              ? () => audience.onToolbarChanged(visible)
              : null,
          source: center.value,
          zoom: zoom,
        );
  return (
    picker,
    (
      stack: KeyedSubtree(
        key: source,
        child: PopScope(
          canPop: !show || defaultTargetPlatform != TargetPlatform.android,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && show) open.value = false;
          },
          child: tags == null
              ? SizedBox.square(
                  dimension: Grid.md,
                  child: Center(
                    child: resolved.hasError
                        ? const Icon(Icons.error_outline)
                        : Semantics(
                            label: 'Checking recipients',
                            child: BuzzAgentIcon(
                              size: Grid.sm,
                              color: context.colors.onSurfaceVariant,
                            ),
                          ),
                  ),
                )
              : _AudienceStack(
                  reducedMotion: reducedMotion,
                  agents: audience.agents,
                  selected: selected,
                  enabled: enabled,
                  onTap: () {
                    final box = source.currentContext?.findRenderObject();
                    if (box is RenderBox && box.attached && box.hasSize) {
                      center.value = box.localToGlobal(
                        box.size.center(Offset.zero),
                      );
                    }
                    coveredQuery.value = query;
                    open.value = !open.value;
                  },
                ),
        ),
      ),
      width: _AudienceStack.widthFor(selected.length),
    ),
  );
}

/// Captures the draft now; applied once the mention checks have settled which
/// tags still notify, it addresses [outgoing] to the audience. `placed` is
/// every tag the send resolved, chips and typed names, with where it starts.
/// False when nobody would hear the message but the chat has agents to pick,
/// so the picker opens instead. Null outside Solo.
bool Function(
  _OutgoingMentions outgoing,
  List<({int start, String pubkey})> placed,
  Map<int, int> nameEnds,
)?
_audienceRoute(
  _MarkdownEditingController controller,
  ComposerAudience? audience,
  ComposeDraft? retry,
) {
  if (audience == null) return null;
  final draft = controller.text;
  // The temporary Retry controller is disposed before membership checks finish.
  final live = controller.mentions;
  return (outgoing, placed, nameEnds) {
    // Legacy Solo sends addressed explicit mentions alone. The stored
    // header is only a fallback, even when today's toolbar differs.
    if (_legacyUpload(retry)) {
      // Older rows have no record of recipients resolved from plain text.
      // A matching name today cannot establish the original identity.
      // Even a name starting inside code can consume its closing
      // delimiter. Only a saved binding proves who that name addressed.
      final savedChips = {
        for (final m in retry!.mentions)
          (m.start, m.end, m.pubkey.toLowerCase()),
      };
      final verified = {
        for (final m in live)
          if (savedChips.contains((m.start, m.end, m.pubkey)) &&
              opensMentionAt(draft, m.start) &&
              nameEnds[m.start] == m.end)
            m.start: m.end,
      };
      var consumed = 0;
      for (final match in '@'.allMatches(draft)) {
        final at = match.start;
        if (match.end == draft.length ||
            draft[match.end].trim().isEmpty ||
            !opensMentionAt(draft, at)) {
          continue;
        }
        if (at < consumed) continue;
        final end = verified[at];
        if (end == null) return false;
        consumed = end;
      }
      if (placed.isNotEmpty && outgoing.pubkeys.isEmpty) return false;
      final saved = retry.soloDestination!;
      final implicit = outgoing.pubkeys.isEmpty && saved.isNotEmpty
          ? [saved]
          : <String>[];
      outgoing.implicitAgents = implicit;
      if (implicit.isNotEmpty) outgoing.pubkeys = implicit;
      return outgoing.pubkeys.isNotEmpty;
    }
    final explicit = outgoing.pubkeys.toSet();
    outgoing.pubkeys = _audienceRecipients(
      draft,
      placed,
      outgoing.pubkeys,
      audience.toolbar,
    );
    outgoing.implicitAgents = [
      for (final key in outgoing.pubkeys)
        if (!explicit.contains(key)) key,
    ];
    if (outgoing.implicitAgents!.any(
      (key) => !audience.agents.any((agent) => agent.pubkey == key),
    )) {
      return false;
    }
    return outgoing.pubkeys.isNotEmpty ||
        (placed.isEmpty && audience.agents.isEmpty && audience.toolbar.isEmpty);
  };
}

bool _legacyUpload(ComposeDraft? retry) =>
    retry != null &&
    retry.soloToolbar == null &&
    retry.soloDestination?.contains('|') == false;

ComposerAudience? _submittedAudience(
  ComposerAudience? live,
  ComposeDraft? retry,
) {
  final saved = retry?.soloToolbar;
  if (live == null || saved == null) return live;
  return ComposerAudience(
    agents: live.agents,
    toolbar: saved,
    onToolbarChanged: live.onToolbarChanged,
  );
}

String? _uploadDestination(
  String? destination,
  _OutgoingMentions outgoing,
  ComposeDraft? retry,
) {
  if (destination == null || outgoing.implicitAgents == null) {
    return destination;
  }
  // Older uploads stored only the original agent key. They still require
  // that destination. New uploads additionally pin the resolved recipients.
  final original = retry?.soloDestination;
  if (original != null && !original.contains('|')) return destination;
  if (original != null && retry?.soloToolbar != null) {
    destination = original.split('|').first;
  }
  final recipients = outgoing.pubkeys.toList()..sort();
  final implicit = outgoing.implicitAgents!.toList()..sort();
  return '$destination|$recipients|$implicit';
}

ComposeBarOnQueueText? _queueWithAudience(
  ComposeBarOnQueueText? queue,
  _OutgoingMentions outgoing,
) => queue == null
    ? null
    : (id, text, content, recipients, tags, {possiblySent}) =>
          ComposerSendOrigin.withAudience(
            outgoing.implicitAgents,
            () => queue(
              id,
              text,
              content,
              recipients,
              tags,
              possiblySent: possiblySent,
            ),
          );

bool _canRetryDestination(
  BuildContext context,
  ComposeDraft? retry,
  String? destination,
) {
  if (retry == null || retry.soloDestination == destination) return true;
  showBuzzToast(
    context,
    destination?.contains('|') == true
        ? 'Recipients changed. Edit the message before retrying.'
        : 'Select the original Solo agent and workspace or edit the message first.',
  );
  return false;
}

void _missingAudience(
  BuildContext context,
  ComposeDraft? retry,
  ValueNotifier<bool> open,
) {
  if (retry != null) {
    showBuzzToast(
      context,
      'Recipients changed. Edit the message before retrying.',
    );
  } else {
    open.value = true;
  }
}

extension _AudiencePreviewCache on _MarkdownEditingController {
  Future<bool> finishPreview() async {
    final pending = pendingPreview;
    final snapshot = preview;
    if (pending == null || snapshot == null) return false;
    final completed = await pending;
    if (preview?.$1 != snapshot.$1 ||
        text != snapshot.$1.$1 ||
        mentions != snapshot.$1.$2 ||
        mentionsInvalid != snapshot.$1.$3) {
      return false;
    }
    preview = (snapshot.$1, completed.result);
    pendingPreview = null;
    return true;
  }

  _ResolvedMentions? currentPreview(_MemberMentions roster) {
    final cached = preview;
    if (cached == null ||
        cached.$1 != (text, mentions, mentionsInvalid, roster) ||
        mentions.any((m) => m.candidate.requiresRevalidation)) {
      return null;
    }
    return cached.$2;
  }
}

// Keep a single submission through preview replacement and membership prompts.
Future<void> _submitOnce(
  ObjectRef<bool> busy,
  _MarkdownEditingController controller,
  ObjectRef<int> revision,
  BuildContext context,
  ObjectRef<Future<void> Function(ComposeDraft?)?> latest,
  ComposeDraft? retry,
) async {
  if (busy.value) return;
  if (controller.changingAudience) {
    showBuzzToast(
      context,
      'Recipients are updating. Check the selection and send again.',
    );
    return;
  }
  busy.value = true;
  try {
    final started = revision.value;
    while (retry == null && controller.pendingPreview != null) {
      final pending = controller.pendingPreview;
      final completed = await controller.finishPreview();
      if (!context.mounted || revision.value != started) return;
      if (!completed && identical(controller.pendingPreview, pending)) {
        showBuzzToast(
          context,
          'Recipients changed. Check the draft and send again.',
        );
        return;
      }
    }
    await latest.value!(retry);
  } finally {
    busy.value = false;
  }
}

List<_ComposerMention> _classifyAudienceDraft(
  (String, List<_ComposerMention>) input,
) {
  final editor = _MarkdownEditingController();
  try {
    return editor._inProse(input.$1, input.$2);
  } finally {
    editor.dispose();
  }
}

Future<bool> _replaceAudienceDraft(
  _MarkdownEditingController controller,
  TextEditingValue value, {
  required List<_ComposerMention> mentions,
  List<TextRange> cuts = const [],
}) async {
  final before = controller.value;
  final bindings = controller.bindings;
  List<_ComposerMention>? live;
  if (value.text.length > 1024 &&
      mentions.isNotEmpty &&
      value.text.contains(RegExp(r'`|~~~|\]|://'))) {
    live = await compute(_classifyAudienceDraft, (value.text, mentions));
    if (controller.audienceDisposed ||
        before != controller.value ||
        bindings != controller.bindings) {
      return false;
    }
  }
  controller.queueCuts = cuts;
  try {
    controller.replaceDraft(
      value,
      mentions: mentions,
      sameDraft: true,
      validated: live,
    );
  } finally {
    controller.queueCuts = const [];
  }
  return true;
}
