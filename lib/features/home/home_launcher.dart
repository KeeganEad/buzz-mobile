import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:flutter/cupertino.dart'
    show CupertinoPageRoute, CupertinoRouteTransitionMixin;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/community/community_provider.dart';
import '../../shared/diagnostics/diagnostic_navigation_observer.dart';
import '../../shared/me/default_agent.dart';
import '../../shared/me/me_sync.dart';
import '../../shared/relay/relay.dart';
import '../../shared/profile/user_cache_provider.dart';
import '../../shared/theme/buzz_icons.dart';
import '../../shared/theme/theme.dart';
import '../../shared/transcription/device_transcription.dart';
import '../../shared/widgets/ios_composition_layer.dart';
import '../activity/activity_provider.dart';
import '../channels/bestie_conversation.dart';
import '../channels/channel.dart';
import '../channels/channels_provider.dart';
import '../profile/profile_provider.dart';
import '../channels/message_content/preview_text.dart';
import '../search/search_provider.dart';
import 'buzz_meadow.dart';
import 'home_activity_detail.dart';
import 'home_agent_stage.dart';
import 'home_bestie.dart';
import 'home_bestie_visual.dart';
import 'home_conversation.dart';
import 'home_direct_nova.dart';
import 'home_detail.dart';
import 'home_inbox_brief.dart';
import 'home_navigation_agent.dart';
import 'home_phone_turn.dart';
import 'home_speech_playback.dart';
import 'home_voice_capture.dart';
import 'network_brief.dart';

export 'home_navigation_agent.dart' show HomeDestination;

part 'home_launcher/briefing.dart';
part 'home_launcher/navigation.dart';
part 'home_launcher/local_commands.dart';
part 'home_launcher/lookups.dart';

// Only the painter listens to the camera. The navigator and briefing text
// stay still while the agent travels over Home.
final _gardenCamera = Provider.autoDispose((ref) {
  final camera = ValueNotifier(Offset.zero);
  ref.onDispose(camera.dispose);
  return camera;
});

/// The active community's daily briefing and voice control.
class HomeLauncher extends HookConsumerWidget {
  const HomeLauncher({
    required this.onNavigate,
    this.voiceNavigation,
    super.key,
  });

  final ValueChanged<HomeCommand> onNavigate;
  final HomeVoiceNavigation? voiceNavigation;

  bool get overlayOnly => voiceNavigation != null;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final viewportWidth = MediaQuery.sizeOf(context).width.round();
    final deviceName = Theme.of(context).platform == TargetPlatform.iOS
        ? (MediaQuery.sizeOf(context).shortestSide >= 600 ? 'iPad' : 'iPhone')
        : 'phone';
    final capture = useMemoized(
      () => HomeVoiceCapture(
        ref.read(deviceTranscriptionProvider),
        ref.read(homeVoiceRecorderFactoryProvider),
      ),
    );
    final phase = useValueListenable(capture);
    final note = useState<String?>(null);
    final bestieDm = useState<String?>(null);
    final suggestedScreen = useRef<HomeDestination?>(null);
    final previousBestieReply = useRef<HomeBestieReply?>(null);
    final transcript = useState<String?>(null);
    final progress = useState<String?>(null);
    final activityView = useState<HomeActivityView?>(null);
    final bestieVisual = useState<HomeBestieReply?>(null);
    final awake = useState(false);
    final showingDestination = useState(false);
    final playback = useMemoized(HomeSpeechPlayback.new);
    final voiceTurn = useRef(0);
    final abort = useRef<Completer<void>?>(null);
    final history = useRef(<HomeConversationMessage>[]);
    final lastLookup = useRef<HomeLookup?>(null);
    final confirmAgents = useRef(false);
    final channelChoices = useRef<List<String>?>(null);
    final selectedBestie = ref.watch(defaultAgentProvider).value;
    final agentName = selectedBestie == null
        ? 'Honeypenny'
        : ref.watch(
                userCacheProvider.select(
                  (cache) => cache[selectedBestie]?.label,
                ),
              ) ??
              'Bestie';
    final memory = useMemoized(HomePhoneMemory.new, [
      ref.watch(meSyncProvider),
      selectedBestie,
    ]);
    final respond = ref.watch(homeConversationProvider);
    final interpretNavigation = ref.watch(homeNavigationInterpreterProvider);
    final shareRelayContext = ref.watch(homeShareRelayContextProvider);
    final nova = ref.watch(homeNovaSpeechProvider);
    final directNova = ref.watch(homeDirectNovaEnabledProvider);
    final novaConfigured = directNova
        ? ref.watch(homeNovaConfiguredProvider).value
        : null;
    final canSpeak = !directNova || (nova != null && novaConfigured != false);
    final novaFailure = directNova && novaConfigured == false
        ? 'For Nova audio, add an OpenAI API key in Settings → Home voice.'
        : 'Nova couldn’t play this reply.';
    final wake = useAnimationController(
      duration: const Duration(milliseconds: 190),
    );
    final reducedMotion = MediaQuery.disableAnimationsOf(context);
    void settle() {
      final target = awake.value && !showingDestination.value ? 1.0 : 0.0;
      if (reducedMotion) {
        wake.value = target;
      } else {
        unawaited(wake.animateTo(target, curve: Curves.easeOutCubic));
      }
    }

    Future<void> cancelTurn() {
      voiceTurn.value++;
      abort.value?.complete();
      abort.value = null;
      capture.cancel();
      return playback.stop();
    }

    void dismiss() {
      voiceNavigation?.releaseBack();
      unawaited(cancelTurn());
      note.value = null;
      bestieDm.value = null;
      transcript.value = null;
      progress.value = null;
      activityView.value = null;
      bestieVisual.value = null;
      history.value = [];
      previousBestieReply.value = null;
      suggestedScreen.value = null;
      lastLookup.value = null;
      confirmAgents.value = false;
      channelChoices.value = null;
      awake.value = false;
      showingDestination.value = false;
      settle();
    }

    useEffect(
      () => () {
        if (voiceNavigation case final navigation?) {
          scheduleMicrotask(navigation.releaseBack);
        }
        unawaited(cancelTurn());
        capture.dispose();
      },
      [capture],
    );
    final speaking = useValueListenable(playback.playing);
    final current = overlayOnly || (ModalRoute.isCurrentOf(context) ?? true);
    useEffect(() {
      if (!current && awake.value) {
        scheduleMicrotask(() {
          if (context.mounted) dismiss();
        });
      }
      return null;
    }, [current]);
    ref.listen(appForegroundProvider, (_, foreground) {
      if (!foreground && awake.value) dismiss();
      if (foreground) {
        final previous = ref.read(networkBriefProvider).asData?.value;
        if (previous != null &&
            !DateUtils.isSameDay(clock.now().toLocal(), previous.date)) {
          ref.invalidate(networkBriefProvider);
        }
      }
    });
    ref.listen(meSyncProvider, (_, _) {
      if (awake.value) dismiss();
    });
    ref.listen(defaultAgentProvider.select((value) => value.value), (
      previous,
      next,
    ) {
      if (awake.value && previous != null && previous != next) dismiss();
    });

    final channels = ref.watch(channelsProvider).asData?.value ?? const [];
    final names = {
      for (final channel in channels)
        if (!channel.isDm && channel.name.isNotEmpty) channel.id: channel.name,
    };
    void open(HomeCommand command) {
      if (!overlayOnly && ModalRoute.isCurrentOf(context) != true) return;
      dismiss();
      if (!overlayOnly && command.destination == HomeDestination.messages) {
        Navigator.of(context).pop();
      } else {
        onNavigate(command);
      }
    }

    void changeActivityView(HomeActivityView? view) {
      unawaited(cancelTurn());
      progress.value = null;
      activityView.value = view;
    }

    void closeVisual() {
      unawaited(cancelTurn());
      progress.value = null;
      bestieVisual.value = null;
      activityView.value = null;
    }

    Future<void> openRow(String destination, String target) async {
      final nav = voiceNavigation;
      final open = nav?.onPhoneOpen;
      if (nav == null || open == null) return;
      unawaited(cancelTurn());
      final turn = voiceTurn.value;
      bool current() =>
          context.mounted && awake.value && voiceTurn.value == turn;
      nav.releaseBack();
      progress.value = 'Opening…';
      try {
        final result = await open(destination, target, current);
        if (!current()) return;
        if (result == 'opened' || result == 'conversation_opened') {
          memory.opened(destination, target, result);
          dismiss();
          return;
        }
      } catch (_) {
        // The sheet remains available if the link no longer resolves.
      }
      if (current()) {
        nav.interceptBack(dismiss);
        progress.value = null;
        note.value = 'I couldn’t open that conversation.';
      }
    }

    Future<void> listen({bool followUp = false}) async {
      if (capture.value != HomeVoicePhase.idle) return;
      if (!followUp) {
        note.value = null;
        transcript.value = null;
      }
      final turn = ++voiceTurn.value;
      final scope = ref.read(meSyncProvider);
      final cancellation = abort.value = Completer<void>();
      bool active() =>
          context.mounted &&
          awake.value &&
          voiceTurn.value == turn &&
          (overlayOnly || ModalRoute.isCurrentOf(context) == true) &&
          ref.read(meSyncProvider) == scope;

      Future<bool> speakReply(String answer) async {
        if (!canSpeak) return false;
        progress.value = 'Replying…';
        return playback.speak(answer, nova: nova);
      }

      try {
        final input = await capture.start(followUp: followUp);
        if (!active()) return;
        if (input == null || input.trim().isEmpty) {
          if (!followUp) note.value = 'I didn’t catch that.';
          return;
        }
        bestieDm.value = null;
        note.value = null;
        transcript.value = input;
        final text = _commandText(input);
        final lower = text.toLowerCase();
        final closing = RegExp(
          r"^(?:thanks|thank you|bye|goodbye|stop|that's all|never mind|nothing else)$",
        ).hasMatch(lower.replaceAll('’', "'"));
        final nav = voiceNavigation;
        String screen() =>
            activityView.value != null || bestieVisual.value != null
            ? 'canvas'
            : nav?.screen(ref) ?? 'home';
        String underlying() => nav?.screen(ref) ?? 'home';
        String? selectedChannel() =>
            const {'channel', 'thread', 'forumPost'}.contains(underlying())
            ? ref.read(relaySessionProvider.notifier).visibleChannelId ??
                  (nav?.topRoute?.isFirst == true
                      ? nav?.workspaceChannel
                      : null)
            : null;

        final origin = nav?.topRoute;
        final originalScreen = screen();
        final channel = selectedChannel();
        bool atOrigin() =>
            active() &&
            nav?.topRoute == origin &&
            screen() == originalScreen &&
            selectedChannel() == channel;

        progress.value = 'Thinking…';
        String? recipient;
        try {
          recipient = await Future.any([
            ref.read(defaultAgentProvider.future),
            cancellation.future.then<String?>((_) => null),
          ]);
        } catch (_) {
          if (active()) {
            note.value = 'I couldn’t load your Bestie for this community.';
          }
          return;
        }
        if (!atOrigin()) return;

        // A capable Bestie owns the entire turn. Keep the old interpreter for
        // unsigned clients and hosts that replied without a context exchange.
        final integrated =
            recipient != null &&
            !closing &&
            nav?.onPhoneOpen != null &&
            ref.read(relayConfigProvider).nsec != null &&
            memory.supportsContext != false;
        var receivedContext = false;
        final previous = previousBestieReply.value?.conversationLinks;
        final inboxRequest = _isInboxRequest(text);
        final informational =
            inboxRequest ||
            _isRecentActivityRequest(text) ||
            _isProfileNameRequest(text) ||
            _isBriefingRequest(text) ||
            _searchQuery(text) != null;
        Future<void> finishLocalAnswer(
          String answer, {
          bool moved = false,
        }) async {
          if (!active()) return;
          note.value = answer;
          final spoke = await speakReply(answer);
          if (!active()) return;
          if (moved) {
            dismiss();
          } else {
            progress.value = null;
            if (spoke) unawaited(listen(followUp: true));
          }
        }

        final local = integrated
            ? null
            : await _resolveLocal(
                ref: ref,
                input: input,
                originalScreen: originalScreen,
                deviceName: deviceName,
                location: channel == null ? null : names[channel],
                suggestedScreen: suggestedScreen,
                channelChoices: channelChoices,
                hasRecentLink: previous?.isNotEmpty == true,
                interpretNavigation: interpretNavigation,
                allowInterpretation:
                    novaConfigured != false && !closing && !confirmAgents.value,
                informational: informational,
                progress: progress,
                atOrigin: atOrigin,
                finishLocalAnswer: finishLocalAnswer,
                cancelled: cancellation.future,
              );
        if (!integrated && (local == null || !atOrigin())) return;
        final command = local?.command;
        final action = local?.action;
        final answerInPlace =
            informational || action == HomeNavigationAction.answerInPlace;
        final channelName = local?.channelName;
        final refersBack =
            action == HomeNavigationAction.referencedConversation;
        final findActiveConversation =
            action == HomeNavigationAction.activeConversation;
        final findConversation =
            action == HomeNavigationAction.findConversation;
        if (recipient != null && !closing) {
          var expectedRoute = origin;
          var expectedScreen = originalScreen;
          var expectedChannel = channel;
          var moved = false;
          var attemptedPhoneAction = false;
          Future<String> openOnPhone(
            String destination,
            String? target,
            bool Function() current,
          ) async {
            if (destination != 'detail' &&
                (answerInPlace ||
                    RegExp(
                      r'^(what|why|where|who|when|how|which|tell me|summarize|read me)\b',
                    ).hasMatch(lower))) {
              return 'blocked';
            }
            attemptedPhoneAction = true;
            if (nav?.onPhoneOpen == null) return 'unavailable';
            if (!current() ||
                expectedRoute != nav!._top ||
                expectedScreen != screen() ||
                expectedChannel != selectedChannel()) {
              return 'screen_changed';
            }
            if (destination == 'detail') {
              if (target == null || !receivedContext) return 'unavailable';
              final sheet = HomeDetail.parse(
                target,
                bestieVisual.value?.detail ?? memory.recent,
              );
              if (sheet == null) return 'unavailable';
              activityView.value = null;
              bestieVisual.value = HomeBestieReply.sheet(sheet);
              note.value = null;
              showingDestination.value = moved = false;
              settle();
              nav.interceptBack(dismiss);
              expectedScreen = screen();
              expectedChannel = selectedChannel();
              await WidgetsBinding.instance.endOfFrame;
              if (!current() ||
                  !identical(bestieVisual.value?.detail, sheet) ||
                  nav.topRoute != expectedRoute) {
                return 'screen_changed';
              }
              memory.shown(sheet);
              return 'opened';
            }
            if (destination == 'back' && expectedScreen == 'canvas') {
              activityView.value = null;
              bestieVisual.value = null;
              moved = true;
              memory.opened(destination, target, 'opened');
              expectedScreen = screen();
              expectedChannel = selectedChannel();
              return 'opened';
            }
            nav.releaseBack();
            final result = await nav.onPhoneOpen!(destination, target, current);
            if (current() &&
                (result == 'opened' || result == 'conversation_opened')) {
              activityView.value = null;
              bestieVisual.value = null;
              memory.opened(destination, target, result);
              expectedRoute = nav.topRoute;
              expectedScreen = screen();
              expectedChannel = selectedChannel();
              showingDestination.value = moved = true;
              settle();
            } else if (current()) {
              nav.interceptBack(dismiss);
            }
            return result;
          }

          Future<void> openTarget(String destination, String? target) async {
            final result = await openOnPhone(destination, target, active);
            await finishLocalAnswer(switch (result) {
              'conversation_opened' => 'Opened the conversation.',
              'opened' when destination == 'back' => 'Went back.',
              'opened' => 'Opened $destination.',
              'ambiguous' => 'Which one did you mean?',
              'screen_changed' => 'Your screen changed before I could open it.',
              _ => 'I couldn’t open that destination here.',
            }, moved: moved);
          }

          if (!integrated && nav?.onPhoneOpen != null) {
            if (command != null) {
              await openTarget(
                command.destination == HomeDestination.agents &&
                        command.query != null
                    ? 'agent'
                    : command.destination.name,
                command.query,
              );
              return;
            }
            if (findActiveConversation) {
              String? recent;
              try {
                recent = await _recentChannel(ref, active);
              } catch (_) {
                // The Bestie can still look up a conversation in the relay.
              }
              if (!active()) return;
              if (recent != null) {
                await openTarget('channel', recent);
                return;
              }
            }
            if (refersBack && previous?.length == 1) {
              await openTarget(
                previous!.single.destination,
                previous.single.target,
              );
              return;
            }
          }
          progress.value = 'Thinking…';
          final HomeBestieReply? response;
          try {
            response = await ref
                .read(homeBestieProvider)
                .ask(
                  recipient: recipient,
                  question: input,
                  viewportWidth: viewportWidth,
                  screen: originalScreen,
                  selectedChannel: channel,
                  readOnPhone: (subject, current) async {
                    if (!current()) return null;
                    switch (subject) {
                      case 'screen':
                        return [screen(), ?selectedChannel()].join(' ');
                      case 'context':
                        receivedContext = true;
                        memory.supportsContext = true;
                        return memory.snapshot(
                          screen: screen(),
                          underlying: underlying(),
                          channel: selectedChannel(),
                          visible: bestieVisual.value?.detail,
                          device: deviceName,
                        );
                      default:
                        return _phoneRead(
                          ref,
                          subject,
                          current,
                          shareRelayContext,
                        );
                    }
                  },
                  cachedChannel: cachedBestieConversation(ref, recipient),
                  cancelled: cancellation.future,
                  isCurrent: active,
                  onStandaloneMessage: (value) => bestieDm.value = value,
                  openOnPhone: nav?.onPhoneOpen == null ? null : openOnPhone,
                );
          } catch (_) {
            if (active()) {
              note.value =
                  'I couldn’t complete that turn with your Bestie. Check the chat before trying again.';
            }
            return;
          }
          if (!active()) return;
          if (response == null) {
            if (bestieDm.value == null) {
              note.value =
                  'No reply to this request yet. Check your Bestie DM for updates.';
            }
            if (moved) dismiss();
            return;
          }
          bestieDm.value = null;
          // A missed read on one turn must not revert a known live host to the classifier.
          memory.supportsContext ??= receivedContext;
          // Older hosts can only send ordinary chat replies. Never republish the turn.
          final fallback = integrated && !receivedContext
              ? _parseCommand(text)
              : null;
          if (fallback != null && !attemptedPhoneAction && !answerInPlace) {
            await openTarget(
              fallback.destination == HomeDestination.agents &&
                      fallback.query != null
                  ? 'agent'
                  : fallback.destination.name,
              fallback.query,
            );
            return;
          }
          previousBestieReply.value = response;
          final links = response.conversationLinks;
          if (!receivedContext &&
              !answerInPlace &&
              !attemptedPhoneAction &&
              nav?.onPhoneOpen != null &&
              links.isNotEmpty) {
            // A Bestie may return a regular DM with citations. The citation
            // supplies a destination; only the owner's request can ask to move.
            final navigate =
                refersBack ||
                _refersToPreviousConversation(lower) ||
                findActiveConversation ||
                _activeConversationRequest.hasMatch(lower) ||
                action == HomeNavigationAction.findConversation ||
                action == HomeNavigationAction.channel ||
                RegExp(
                  r'^(?:open|take me to|go to|bring up|pull up) (?:an? |the |that |this )?(?:conversation|thread|channel|message|discussion|link)\b',
                ).hasMatch(lower);
            if (navigate) {
              if (links.length == 1) {
                await openTarget(links.single.destination, links.single.target);
              } else {
                await finishLocalAnswer(
                  'Which of those conversations should I open?',
                );
              }
              return;
            }
          }
          note.value = response.display;
          if (!moved &&
              !receivedContext &&
              (response.hasVisual ||
                  RegExp(
                    r'\b(visualize|visualise|visualization|chart|graph|diagram|plot)\b',
                  ).hasMatch(lower))) {
            activityView.value = null;
            bestieVisual.value = response;
          }
          final spoke = await speakReply(response.spoken);
          if (!active()) return;
          if (moved) {
            dismiss();
          } else if (spoke) {
            progress.value = null;
            unawaited(listen(followUp: true));
          } else if (directNova || nova != null) {
            note.value = '${response.display}\n\n$novaFailure';
          }
          return;
        }
        final visibleActivity = activityView.value;
        final activityCommand = _activityCommand(lower, visibleActivity);
        if (activityCommand != null) {
          bestieVisual.value = null;
          final range = activityCommand.range;
          if (visibleActivity?.range != range || activityCommand.rank == null) {
            activityView.value = (range: range, channelId: null);
          }
          note.value = null;
          progress.value = 'Checking channel activity…';
          // Let the view subscribe before speech reads the same snapshot.
          await WidgetsBinding.instance.endOfFrame;
          if (!active()) return;
          String spoken;
          try {
            final activity = await ref.read(homeActivityProvider(range).future);
            if (!active()) return;
            final rank = activityCommand.rank;
            if (rank != null && rank < activity.channels.length) {
              final ranked = activity.channels[rank];
              activityView.value = (range: range, channelId: ranked.channel.id);
              spoken =
                  'I opened the channel with ${ranked.messages.length} messages in this view.';
            } else if (rank != null) {
              spoken = 'There aren’t that many channels in this view.';
            } else if (activity.channels.isEmpty) {
              spoken = 'There’s no team channel activity in this period.';
            } else {
              final count = activity.channels.first.messages.length;
              spoken = activity.capped
                  ? 'In the available activity, the busiest channel has $count messages.'
                  : 'The busiest channel has $count messages.';
            }
          } catch (_) {
            if (!active()) return;
            spoken = 'I couldn’t load the channel activity.';
          }
          final spoke = await speakReply(spoken);
          if (active() && !spoke && (directNova || nova != null)) {
            note.value = novaFailure;
          }
          if (active() && spoke) {
            progress.value = null;
            unawaited(listen(followUp: true));
          }
          return;
        }
        if ((visibleActivity != null || bestieVisual.value != null) &&
            const {
              'close',
              'close this',
              'close the chart',
              'close the visual',
              'close top channels',
            }.contains(lower)) {
          closeVisual();
          return;
        }
        final wasConfirmingAgents = confirmAgents.value;
        confirmAgents.value = false;
        if (wasConfirmingAgents &&
            const {'yes', 'yeah', 'yep', 'sure', 'correct'}.contains(lower)) {
          open((destination: HomeDestination.agents, query: null));
          return;
        }
        if (command != null) {
          if (command.destination == HomeDestination.back &&
              (activityView.value != null || bestieVisual.value != null)) {
            closeVisual();
          } else {
            open(command);
          }
          return;
        }
        final userMessage = (role: 'user', content: input);
        final messages = [...history.value, userMessage];
        final HomeConversationReply reply;
        String? localSpoken;
        if (closing) {
          reply = (
            action: HomeConversationAction.reply,
            text: 'Okay.',
            query: null,
          );
        } else if (_navigationPrefix.hasMatch(lower) &&
            RegExp(
              r'^(?:my |the )?(?:18|eighteen) section$',
            ).hasMatch(lower.replaceFirst(_navigationPrefix, ''))) {
          confirmAgents.value = true;
          reply = (
            action: HomeConversationAction.clarify,
            text: 'Did you mean Agents?',
            query: null,
          );
        } else if (wasConfirmingAgents &&
            const {'no', 'nope'}.contains(lower)) {
          reply = (
            action: HomeConversationAction.clarify,
            text: 'Which section should I open?',
            query: null,
          );
        } else if (refersBack || findConversation) {
          channelChoices.value = const [];
          reply = (
            action: HomeConversationAction.clarify,
            text: 'Which conversation should I open?',
            query: null,
          );
        } else if (findActiveConversation) {
          final origin = voiceNavigation?._top;
          progress.value = 'Looking for a conversation…';
          String? target;
          String feedback =
              'I didn’t find a channel with a conversation in the last hour.';
          try {
            target = await _recentChannel(ref, active);
          } catch (_) {
            feedback = 'I couldn’t check recent channel activity. Try again.';
          }
          if (!active() || voiceNavigation?._top != origin) return;
          if (target != null) {
            open((destination: HomeDestination.channel, query: target));
            return;
          }
          reply = (
            action: HomeConversationAction.reply,
            text: feedback,
            query: null,
          );
        } else if (!answerInPlace && channelName != null) {
          channelChoices.value = const [];
          reply = (
            action: HomeConversationAction.clarify,
            text: channelName.isEmpty
                ? 'Which channel should I open?'
                : 'I couldn’t find that channel here. What’s its exact name?',
            query: null,
          );
        } else if (_isProfileNameRequest(text)) {
          String? name;
          try {
            final profile = await ref
                .read(profileProvider.future)
                .timeout(const Duration(seconds: 3));
            if (!active()) return;
            if (profile != null &&
                profile.pubkey == ref.read(myPubkeyProvider)) {
              name = profile.displayName?.trim();
            }
          } catch (_) {
            if (!active()) return;
          }
          final hasName = name != null && name.isNotEmpty;
          localSpoken = hasName
              ? 'Your Buzz display name is shown here.'
              : 'I couldn’t find a display name for this Buzz profile.';
          reply = (
            action: HomeConversationAction.reply,
            text: hasName ? 'Your Buzz display name is $name.' : localSpoken,
            query: null,
          );
        } else if (_isRecentActivityRequest(text)) {
          reply = (
            action: HomeConversationAction.recentActivity,
            text: '',
            query: null,
          );
        } else if (inboxRequest) {
          reply = (
            action: HomeConversationAction.inboxBrief,
            text: '',
            query: null,
          );
        } else if (_searchQuery(text) case final query?) {
          reply = (
            action: HomeConversationAction.search,
            text: '',
            query: query,
          );
        } else if (_isBriefingRequest(text)) {
          reply = (
            action: HomeConversationAction.briefing,
            text: '',
            query: null,
          );
        } else if (respond != null) {
          progress.value = 'Thinking…';
          try {
            reply = await respond(
              messages,
              cancellation.future,
              previousLookup: lastLookup.value,
            );
          } on HomeConversationFailure catch (error) {
            if (active()) note.value = error.message;
            return;
          } catch (_) {
            if (active()) {
              note.value = 'The voice service couldn’t answer. Try again.';
            }
            return;
          }
          if (!active()) return;
        } else {
          reply = (
            action: HomeConversationAction.reply,
            text:
                'OpenAI isn’t connected. I can check Activity, read the briefing, search Buzz, or open a screen.',
            query: null,
          );
        }

        final result = await _localLookup(
          ref: ref,
          reply: reply,
          active: active,
          progress: progress,
          note: note,
          text: text,
          shareRelayContext: shareRelayContext,
          names: names,
          open: open,
        );
        if (!active() || result == null) return;
        final (:answer, :lookup, :summaryForConversation, :excerpts) = result;
        var display = answer;
        var spoken = localSpoken ?? summaryForConversation ?? answer;
        var followUpRequested = reply.action == HomeConversationAction.clarify;
        if (lookup != null) {
          final previous = lastLookup.value;
          lastLookup.value = lookup;
          if (respond != null && shareRelayContext && excerpts.isNotEmpty) {
            note.value = answer;
            progress.value = 'Summarizing…';
            try {
              final grounded = await respond(
                messages,
                cancellation.future,
                previousLookup: previous,
                result: (lookup: lookup, overview: spoken, excerpts: excerpts),
              );
              if (!active()) return;
              if (grounded.action == HomeConversationAction.reply ||
                  grounded.action == HomeConversationAction.clarify) {
                spoken = grounded.text;
                display = '$spoken\n\n$answer';
                followUpRequested =
                    grounded.action == HomeConversationAction.clarify;
              }
            } on HomeConversationFailure {
              if (!active()) return;
            }
          }
        }
        note.value = display;
        history.value = [
          ...messages.skip(messages.length > 9 ? messages.length - 9 : 0),
          (role: 'assistant', content: spoken),
        ];
        final spoke = await speakReply(spoken);
        if (!active()) return;
        if (!spoke && (directNova || nova != null)) {
          note.value = '$display\n\n$novaFailure';
        }
        if (spoke && !closing && (followUpRequested || respond != null)) {
          progress.value = null;
          unawaited(listen(followUp: true));
        }
      } on HomeVoiceUnavailable {
        if (active()) {
          note.value =
              'On-device speech is unavailable for this device or language.';
        }
      } on StateError catch (error) {
        if (active()) note.value = error.message;
      } catch (_) {
        if (active()) note.value = 'Couldn’t recognize speech. Try again.';
      } finally {
        if (active()) progress.value = null;
        if (identical(abort.value, cancellation)) abort.value = null;
      }
    }

    Future<void> interruptReply() async {
      if (!playback.hasReply) return;
      final stopped = cancelTurn();
      final turn = voiceTurn.value;
      await stopped;
      if (!context.mounted || !awake.value || turn != voiceTurn.value) return;
      progress.value = null;
      await listen(followUp: true);
    }

    void activate() {
      FocusManager.instance.primaryFocus?.unfocus();
      voiceNavigation?.interceptBack(() {
        if (context.mounted && awake.value) dismiss();
      });
      if (showingDestination.value) unawaited(cancelTurn());
      showingDestination.value = false;
      awake.value = true;
      settle();
      unawaited(listen());
    }

    useEffect(() {
      if (awake.value && phase == HomeVoicePhase.listening) {
        unawaited(HapticFeedback.selectionClick());
      } else if (awake.value && phase == HomeVoicePhase.recognizing) {
        unawaited(HapticFeedback.lightImpact());
      }
      return null;
    }, [phase]);

    final accent = chatColorChoices[1].dark;
    final status = switch (phase) {
      HomeVoicePhase.preparing => 'Getting ready…',
      HomeVoicePhase.listening => 'Listening…',
      HomeVoicePhase.recognizing => 'Thinking…',
      HomeVoicePhase.idle => speaking ? 'Speaking…' : progress.value,
    };
    final view = activityView.value;
    final visual = bestieVisual.value;
    final listening = phase == HomeVoicePhase.listening;
    final beeMotion = !awake.value
        ? BuzzBeeMotion.resting
        : speaking
        ? BuzzBeeMotion.speaking
        : listening
        ? BuzzBeeMotion.listening
        : phase != HomeVoicePhase.idle || progress.value != null
        ? BuzzBeeMotion.thinking
        : BuzzBeeMotion.resting;
    final dmNote = bestieDm.value == null
        ? null
        : 'New Bestie DM\n${bestieDm.value}';
    final visualNote =
        dmNote ?? (note.value == visual?.display ? null : note.value);
    final stage = Material(
      type: MaterialType.transparency,
      child: HomeAgentStage(
        agentName: agentName,
        camera: ref.watch(_gardenCamera),
        // Sheets can change without rebuilding the overlay above the navigator.
        onHome: () =>
            voiceNavigation == null ||
            (voiceNavigation!.topRoute?.isFirst == true &&
                voiceNavigation!.workspaceScreen == 'home'),
        wake: wake,
        awake: awake.value && !showingDestination.value,
        accent: accent,
        motion: beeMotion,
        status: status,
        transcript: transcript.value,
        reply: note.value,
        dmNote: dmNote,
        microphoneLevel: capture.audioLevel,
        onWake: activate,
        onDismiss: dismiss,
        onSettle: settle,
        onFinish: listening ? capture.finish : null,
        onInterrupt:
            awake.value && !showingDestination.value && playback.hasReply
            ? interruptReply
            : null,
        onTalk:
            awake.value &&
                phase == HomeVoicePhase.idle &&
                progress.value == null
            ? listen
            : null,
        compact: view != null || visual != null,
      ),
    );
    if (view != null || visual != null) {
      return PopScope(
        canPop: false,
        onPopInvokedWithResult: (didPop, _) {
          if (!didPop) closeVisual();
        },
        child: BlockSemantics(
          child: IosCompositionLayer(
            color: AppTheme.dark().colorScheme.surface,
            child: Theme(
              data: AppTheme.dark(),
              child: Scaffold(
                body: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (view != null)
                      HomeActivityDetail(
                        view: view,
                        onChange: changeActivityView,
                        onClose: closeVisual,
                      )
                    else
                      HomeBestieVisual(
                        reply: visual!,
                        onClose: closeVisual,
                        onOpen: openRow,
                      ),
                    if (status != null || visualNote != null)
                      SafeArea(
                        child: Align(
                          alignment: Alignment.bottomLeft,
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(
                              Grid.gutter,
                              0,
                              Grid.xxl + Grid.lg,
                              Grid.sm,
                            ),
                            child: Material(
                              color: AppTheme.dark().colorScheme.surface,
                              child: Semantics(
                                liveRegion: true,
                                child: Column(
                                  mainAxisSize: MainAxisSize.min,
                                  crossAxisAlignment: CrossAxisAlignment.start,
                                  children: [
                                    if (visualNote != null)
                                      Text(
                                        visualNote,
                                        maxLines: 3,
                                        overflow: TextOverflow.ellipsis,
                                      ),
                                    if (status != null) Text(status),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    stage,
                  ],
                ),
              ),
            ),
          ),
        ),
      );
    }
    return Stack(
      fit: StackFit.expand,
      children: [
        if (!overlayOnly)
          HomeBriefing(
            voiceRaised: awake.value,
            onMessages: () =>
                open((destination: HomeDestination.messages, query: null)),
          ),
        BlockSemantics(
          blocking: awake.value && !showingDestination.value,
          child: stage,
        ),
      ],
    );
  }
}
