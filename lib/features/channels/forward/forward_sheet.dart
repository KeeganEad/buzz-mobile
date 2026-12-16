import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../../shared/drafts/compose_drafts_provider.dart';
import '../../../shared/forward/forward_snapshot.dart';
import '../../../shared/relay/relay.dart';
import '../../../shared/theme/buzz_icons.dart';
import '../../../shared/widgets/buzz_titled_sheet_layout.dart';
import '../../../shared/widgets/feedback_snackbar.dart';
import '../../../shared/widgets/ios_glass_navigation_action.dart';
import '../../../shared/widgets/ios_glass_navigation_button.dart';
import '../../../shared/widgets/modal_presentation.dart';
import '../channels_provider.dart';
import '../mentions/mention_candidates_provider.dart';
import '../timeline_message.dart';
import 'forward_directory.dart';
import 'forward_models.dart';
import 'forward_note.dart';
import 'forward_picker.dart';
import 'forward_prefill.dart';
import 'forward_sender.dart';
import 'forward_source.dart';

/// How the Forward sheet gets its [ForwardSender], given the sheet's ref and
/// whether the app is still in the community the forward began in. The app
/// sends through its own relay session; a host that sends another way
/// replaces this.
final forwardSenderProvider =
    Provider<ForwardSender Function(WidgetRef, bool Function() stillCurrent)>(
      (ref) =>
          (sheetRef, stillCurrent) =>
              AppForwardSender(sheetRef, stillCurrent: stillCurrent),
    );

/// Opens the Send to sheet for [message] and, once it is on its way, says
/// where it is going.
///
/// [context] and [container] belong to the page, not the long-pressed row:
/// a new message can rebuild the row away while the sheet is up.
/// [stillCurrent] says whether the app is still in the community the message
/// was long-pressed in; nothing opens or sends once it isn't.
Future<void> showForwardSheet(
  BuildContext context,
  ProviderContainer container, {
  required String channelId,
  required TimelineMessage message,
  required bool Function() stillCurrent,
}) async {
  if (!stillCurrent()) return;
  final messenger = ScaffoldMessenger.maybeOf(context);
  final ForwardPayload payload;
  try {
    payload = forwardPayloadFor(
      container,
      channelId: channelId,
      message: message,
    );
  } on ForwardProblem catch (problem) {
    messenger?.showFeedbackSnackBar(
      SnackBar(content: Text(problem.message)),
      kind: ToastKind.error,
    );
    return;
  }
  final source = container.read(channelByIdProvider(channelId));
  final mediaQuery = MediaQuery.of(context);
  final delivery = await showBuzzModalBottomSheet<ForwardDelivery>(
    context: context,
    showCloseButton: false,
    isScrollControlled: true,
    useSafeArea: true,
    constraints: BoxConstraints(
      maxHeight: mediaQuery.size.height - mediaQuery.viewPadding.top,
    ),
    builder: (_) => SizedBox(
      height: double.infinity,
      child: ForwardSheet(
        payload: payload,
        sourceChannelId: channelId,
        // An unknown source counts as private, as on desktop.
        sourcePrivate:
            source == null || source.isPrivate || source.isDm || source.isSolo,
        draftKey: 'forward-note:${message.id}',
        stillCurrent: stillCurrent,
      ),
    ),
  );
  if (delivery == null) return;
  messenger?.showFeedbackSnackBar(
    SnackBar(content: Text('Sending to ${delivery.label}')),
    kind: ToastKind.success,
  );
}

/// Pick where to forward, then add an optional note and send. Sends through
/// [forwardSenderProvider], which a host other than the app replaces.
class ForwardSheet extends HookConsumerWidget {
  const ForwardSheet({
    super.key,
    required this.payload,
    required this.sourceChannelId,
    required this.sourcePrivate,
    required this.draftKey,
    required this.stillCurrent,
  });

  final ForwardPayload payload;
  final String sourceChannelId;
  final bool sourcePrivate;
  final String draftKey;
  final bool Function() stillCurrent;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final target = useState<ForwardTarget?>(null);
    final picked = useState<List<ForwardPerson>>(const []);
    final query = useState('');
    final sending = useState(false);
    final error = useState<String?>(null);
    final me = ref.watch(myPubkeyProvider);
    // Made once, through the sheet's own ref, so a rebuilt sheet keeps the
    // DM or Solo chat a first try made.
    final sender = useMemoized(
      () => ref.read(forwardSenderProvider)(ref, stillCurrent),
    );

    // The forward's note is kept while the destination changes and dropped
    // with the sheet.
    final drafts = ref.read(composeDraftsProvider.notifier);
    useEffect(
      () =>
          () => Future.microtask(() => drafts.remove(draftKey)),
      [draftKey],
    );

    // A Solo chat's note starts with a mention of its agent, which the note
    // keeps while it is untouched and the destination changes.
    final prefilled = useRef<String?>(null);
    void choose(ForwardTarget value) {
      final draft = drafts.draftFor(draftKey);
      final text = draft?.text ?? '';
      if (text.trim().isEmpty || text == prefilled.value) {
        final prefill = forwardNotePrefill(ref, value, me);
        if (prefill != null) {
          drafts.save(
            key: draftKey,
            channelId: draftKey,
            text: prefill.text,
            mentions: prefill.mentions,
          );
        } else if (draft != null) {
          drafts.remove(draftKey);
        }
        prefilled.value = prefill?.text;
      }
      target.value = value;
    }

    final data = ref.watch(forwardPickerDataProvider(query.value));
    final chosen = target.value;

    Future<void> send(
      String note,
      List<String> mentions, {
      List<List<String>> mediaTags = const [],
    }) async {
      final destination = target.value!;
      final hasMentions =
          mentions.isNotEmpty ||
          mediaTags.any((t) => t.length == 2 && t[0] == 'mention');
      sending.value = true;
      error.value = null;
      try {
        final event = composeForward(
          payload,
          note,
          noteTags: mediaTags,
          hasMentions: hasMentions,
        );
        final delivery = await sender.send(
          ForwardRequest(
            target: destination,
            event: event,
            mentionPubkeys: mentions,
            note: note,
          ),
        );
        if (context.mounted) Navigator.of(context).pop(delivery);
      } on ForwardProblem catch (problem) {
        error.value = problem.message;
        throw Exception(problem.message);
      } catch (failure) {
        error.value = failure is StateError
            ? failure.message
            : relayErrorText(failure);
        // The composer reads a StateError as a community switch.
        throw failure is StateError ? Exception(failure.message) : failure;
      } finally {
        if (context.mounted) sending.value = false;
      }
    }

    final ios = defaultTargetPlatform == TargetPlatform.iOS;
    final close = sending.value ? null : () => Navigator.of(context).pop();
    final back = chosen != null && !sending.value
        ? () {
            target.value = null;
            error.value = null;
          }
        : close;
    final sheet = PopScope(
      canPop: !sending.value,
      child: BuzzTitledSheetLayout(
        title: chosen == null ? 'Forward to' : 'Forward',
        // Close asks the route, so the PopScope above holds the sheet open
        // while a send is in flight and the note can't be lost to a failure.
        onClose: () => Navigator.of(context).maybePop(),
        // The header supplies Close on the trailing side; the note step adds
        // Back, so the picker never shows two close buttons.
        leading: chosen == null
            ? null
            : ios
            ? IosGlassNavigationButton(
                icon: IosGlassNavigationIcon.back,
                semanticLabel: 'Back',
                onPressed: back,
              )
            : IconButton(
                tooltip: 'Back',
                onPressed: back,
                icon: const Icon(BuzzIcons.chevronLeft),
              ),
        trailing: chosen == null && picked.value.isNotEmpty
            ? (ios
                  ? IosGlassNavigationAction(
                      key: const Key('forward-next'),
                      width: 80,
                      label: 'Next',
                      onPressed: () =>
                          choose(ForwardPeopleTarget(picked.value)),
                    )
                  : TextButton(
                      key: const Key('forward-next'),
                      onPressed: () =>
                          choose(ForwardPeopleTarget(picked.value)),
                      child: const Text('Next'),
                    ))
            : null,
        child: chosen == null
            ? ForwardPicker(
                data: data,
                picked: picked.value,
                maxPeople: forwardMaxPeople,
                onQueryChanged: (value) => query.value = value,
                onChoose: choose,
                onPickPerson: (person) {
                  picked.value = [...picked.value, person];
                  ref
                      .read(mentionHistoryProvider.notifier)
                      .remember(forwardMentionHistoryKey, person.pubkey);
                },
                onRemovePerson: (person) => picked.value = [
                  for (final p in picked.value)
                    if (p.pubkey != person.pubkey) p,
                ],
                onRetrySearch: () => ref.invalidate(
                  mentionUserSearchProvider(query.value.trim()),
                ),
              )
            : ForwardNote(
                target: chosen,
                snapshot: payload.snapshot,
                draftKey: draftKey,
                me: me,
                disclosure: forwardDisclosure(
                  sourcePrivate: sourcePrivate,
                  sourceChannelId: sourceChannelId,
                  target: chosen,
                ),
                error: error.value,
                onSend: send,
                onChangeTarget: sending.value
                    ? null
                    : () => target.value = null,
              ),
      ),
    );
    // A drag down dismisses a bottom sheet without asking the route, so a
    // send in flight claims vertical drags inside the sheet first.
    return GestureDetector(
      onVerticalDragStart: sending.value ? (_) {} : null,
      child: sheet,
    );
  }
}
