part of '../home_launcher.dart';

String _commandText(String input) => input
    .trim()
    .replaceAll(RegExp(r'\s+'), ' ')
    .replaceFirst(
      RegExp(
        r'^(?:hey[ ,]+)?(?:honeypenny|honey penny|buzz)[, ]+',
        caseSensitive: false,
      ),
      '',
    )
    .replaceFirst(
      RegExp(r'^(?:great|okay|ok|alright), +', caseSensitive: false),
      '',
    )
    .replaceFirst(RegExp(r'^(?:hey|hi)[, ]+', caseSensitive: false), '')
    .replaceFirst(
      RegExp(
        r'^(?:please )?(?:(?:can|could|would) you )?(?:please )?',
        caseSensitive: false,
      ),
      '',
    )
    .replaceFirst(RegExp(r'[.!?]+$'), '')
    .replaceFirst(RegExp(r',? please$', caseSensitive: false), '');

final _navigationPrefix = RegExp(
  r'^(?:open(?: up)?|show(?: me)?|(?:go|take me|bring me)(?: back)? to|return(?: me)? to|switch to|back to|bring up|pull up) ',
);

HomeCommand? _parseCommand(String text) {
  final lower = text.toLowerCase();
  if (const {'back', 'go back', 'take me back'}.contains(lower)) {
    return (destination: HomeDestination.back, query: null);
  }
  if (const {'go home', 'take me home', 'bring me home'}.contains(lower)) {
    return (destination: HomeDestination.home, query: null);
  }
  if (!_navigationPrefix.hasMatch(lower)) return null;
  final label = lower
      .replaceFirst(_navigationPrefix, '')
      .replaceFirst(RegExp(r'^(?:my|the) '), '')
      .replaceFirst(RegExp(r' (?:page|screen|tab|section)$'), '');
  if (label == 'front' || label == 'main') {
    return (destination: HomeDestination.home, query: null);
  }
  if (label == 'agent') {
    return (destination: HomeDestination.agents, query: null);
  }
  if (label == 'inbox') {
    return (destination: HomeDestination.activity, query: null);
  }
  if (label == 'message list') {
    return (destination: HomeDestination.messages, query: null);
  }
  if (HomeDestination.sections[label] case final destination?) {
    return (destination: destination, query: null);
  }
  final namedAgent = RegExp(
    r'^(?:open|show me|pull up) (?:the )?agent (?:profile (?:for )?)?(.+)$',
    caseSensitive: false,
  ).firstMatch(text)?.group(1);
  return namedAgent != null
      ? (destination: HomeDestination.agents, query: namedAgent)
      : null;
}

final _channelSeparators = RegExp(r'[\s_-]+');
String _channelNameKey(String name) =>
    name.toLowerCase().replaceAll(_channelSeparators, ' ').trim();

bool _refersToPreviousConversation(String text) {
  final command =
      _commandText(
            text.replaceFirst(
              RegExp(r'^(?:(?:ok(?:ay)?|all ?right|just)[, ]+)+'),
              '',
            ),
          )
          .replaceFirst(RegExp(r'^just '), '')
          .replaceFirst(
            RegExp(r' so (?:i|we) can (?:see|read|look at) (?:it|that)$'),
            '',
          );
  if (command == 'take me there' || command == 'go there') return true;
  final target = command.replaceFirst(_navigationPrefix, '');
  return target != command &&
      RegExp(
        r'^(?:it|(?:that|the|this) (?:conversation|channel|thread|discussion|message|link)(?: you (?:just )?mentioned)?)$',
      ).hasMatch(target);
}

final _activeConversationRequest = RegExp(
  r'^(?:open|go to|take me(?: to)?|bring up|pull up|show me) (?:an? |the |any )?'
  r'(?:(?:active|busy) (?:channel|conversation)|(?:channel|somewhere|place) '
  r'(?:where (?:(?:a |an |the )?(?:conversation|discussion|chat) (?:is happening|is going on)|'
  r"people are (?:talking|chatting)|there(?:'s| is) (?:a |an )?(?:conversation|discussion|chat)(?: happening| going on)?)|"
  r'with (?:an? )?(?:active|ongoing) (?:conversation|discussion|chat)))'
  r'(?: right now| now| today)?$',
);

String? _spokenChannelName(String text) {
  final prefix = _navigationPrefix.firstMatch(text);
  if (prefix == null) return null;
  final target = text.substring(prefix.end).replaceFirst(RegExp(r'^the '), '');
  final marker = RegExp(
    r'^(?:#\s*|hash ?tag\s+|channel\s+(?:(?:called|named)\s+)?)',
  );
  if (!marker.hasMatch(target) &&
      (prefix[0]!.startsWith('show') || RegExp(r'^where\b').hasMatch(target))) {
    return null;
  }
  if (target == 'channel' || target == 'a channel') return '';
  return target.replaceFirst(marker, '').replaceFirst(RegExp(r' channel$'), '');
}

List<Channel> _matchingChannels(List<Channel>? channels, String name) {
  final key = _channelNameKey(name);
  if (key.isEmpty) return const [];
  final matches = [
    for (final channel in channels ?? const <Channel>[])
      if (!channel.isDm &&
          (channel.isMember || (channel.canJoin && !channel.isUnlisted)) &&
          _channelNameKey(channel.name) == key)
        channel,
  ];
  if (!name.contains(RegExp(r'[-_]'))) return matches;
  final exact = matches
      .where((channel) => channel.name.toLowerCase() == name.toLowerCase())
      .toList();
  return exact.isEmpty ? matches : exact;
}

String? _searchQuery(String text) => RegExp(
  r'^(?:search(?: for)?|find) (.+)$',
  caseSensitive: false,
).firstMatch(text)?.group(1);

bool _isProfileNameRequest(String text) => RegExp(
  r"^(?:(?:tell me|say) )?(?:(?:what(?:'s| is) )?my (?:buzz )?(?:profile name|display name|name)|who am i|do you know my name)$",
).hasMatch(text.toLowerCase().replaceAll('’', "'"));

bool _isRecentActivityRequest(String text) {
  final request = text.toLowerCase().replaceAll('’', "'");
  return RegExp(
    r"^(?:(?:tell me|show me|give me|read me|what's|what are|what is) )?(?:the |my )?(?:latest|newest|(?:most )?recent|last few)(?:(?: (?:messages|items|updates))?(?: (?:in|from|on) (?:my |the )?(?:activity|inbox))| (?:messages|activity|inbox items))$",
  ).hasMatch(request);
}

bool _isInboxRequest(String text) {
  final request = text
      .toLowerCase()
      .replaceAll('’', "'")
      .replaceFirst(RegExp(r'^(?:check if|check|tell me|show me) '), '')
      .replaceFirst(
        RegExp(r"^(?:do i have|have i got|is there|are there|there's) "),
        '',
      )
      .replaceFirst(RegExp(r"^(?:any(?:thing)?|what's|what is|what) "), '');
  return RegExp(
    r'^(?:my |the )?(?:(?:new|unread) )?(?:(?:messages|mentions|replies|dms)(?: (?:in|on|from) (?:my |the )?(?:inbox|activity))?|inbox|(?:in|on|from) (?:my |the )?(?:inbox|activity))$',
  ).hasMatch(request);
}

bool _isBriefingRequest(String text) {
  final scope = RegExp(
    r' (?:in|on|across) (?:the )?(?:buzz(?: network| community)?|network|community)$',
  );
  final request = text
      .toLowerCase()
      .replaceAll('’', "'")
      .replaceFirst(RegExp(r'^(?:tell me|have a look at|check|look at) '), '')
      .replaceFirst(scope, '')
      .replaceFirst(RegExp(r' today$'), '')
      .replaceFirst(scope, '');
  return const {
    'catch me up',
    'refresh',
    'refresh the briefing',
    'give me a briefing',
    'give me the briefing',
    'give me an update',
    'what happened',
    'what did i miss',
    'what i missed',
    "what's happening",
    "what's going on",
    "what's new",
    'anything new',
  }.contains(request);
}

({HomeActivityRange range, int? rank})? _activityCommand(
  String text,
  HomeActivityView? current,
) {
  final range = RegExp(r'\bthis week\b').hasMatch(text)
      ? HomeActivityRange.thisWeek
      : HomeActivityRange.today;
  final requestsChart = RegExp(
    r'\b(?:top (?:3 |three )?channels|(?:busiest|most active) channels|channels with the most activity|channel activity chart)\b',
  ).hasMatch(text);
  if (requestsChart) return (range: range, rank: null);
  if (current == null) return null;
  if (RegExp(
    r'^(?:(?:make that|show me|switch to|what about) )?(?:today|this week)$',
  ).hasMatch(text)) {
    return (range: range, rank: null);
  }
  if (const {'back to top channels', 'back to the chart'}.contains(text)) {
    return (range: current.range, rank: null);
  }
  final ordinal = RegExp(
    r'^(?:(?:open|show me|what about|tell me about) )?(?:the )?(first|second|third)(?: (?:one|channel))?$',
  ).firstMatch(text)?.group(1);
  return ordinal == null
      ? null
      : (
          range: current.range,
          rank: const ['first', 'second', 'third'].indexOf(ordinal),
        );
}

/// Only for clients without a live Bestie tool session.
Future<
  ({HomeCommand? command, HomeNavigationAction? action, String? channelName})?
>
_resolveLocal({
  required WidgetRef ref,
  required String input,
  required String originalScreen,
  required String deviceName,
  required String? location,
  required ObjectRef<HomeDestination?> suggestedScreen,
  required ObjectRef<List<String>?> channelChoices,
  required bool hasRecentLink,
  required HomeNavigationInterpreter? interpretNavigation,
  required bool allowInterpretation,
  required bool informational,
  required ValueNotifier<String?> progress,
  required bool Function() atOrigin,
  required Future<void> Function(String) finishLocalAnswer,
  required Future<void> cancelled,
}) async {
  final text = _commandText(input);
  final lower = text.toLowerCase();
  final inboxRequest = _isInboxRequest(text);
  final suggestion = suggestedScreen.value;
  suggestedScreen.value = null;
  final followSuggestion =
      suggestion != null &&
      const {
        'go there',
        'take me there',
        'open it',
        'open that',
        'show me that screen',
      }.contains(lower);
  final direct = followSuggestion
      ? (destination: suggestion, query: null)
      : inboxRequest
      ? null
      : _parseCommand(text);
  final reference = _refersToPreviousConversation(lower);
  final activeRequest = _activeConversationRequest.hasMatch(
    lower.replaceAll('’', "'"),
  );
  final choices = channelChoices.value;
  channelChoices.value = null;
  final choice = switch (lower) {
    'first' || 'the first one' || 'one' || '1' => 0,
    'second' || 'the second one' || 'two' || '2' => 1,
    'third' || 'the third one' || 'three' || '3' => 2,
    _ => null,
  };
  final selectedId =
      choice != null && choices != null && choice < choices.length
      ? choices[choice]
      : null;
  final spokenName = _spokenChannelName(lower);
  List<Channel> matchingChannels(String name) =>
      _matchingChannels(ref.read(channelsProvider).value, name);
  final clarifiedName = choices != null && matchingChannels(lower).isNotEmpty
      ? lower
      : null;
  final explicitChannel =
      spokenName != null &&
      RegExp(
        r'^(?:the )?(?:#|hash ?tag |channel (?!where |with |about |that ))| channel$',
      ).hasMatch(lower.replaceFirst(_navigationPrefix, ''));

  HomeNavigationIntent? intent;

  if (RegExp(
    r'^(?:(?:what|which) (?:buzz )?screen am i on|where am i(?: (?:in|inside) buzz| right now)?|what device am i (?:on|using))$',
  ).hasMatch(lower)) {
    intent = (action: HomeNavigationAction.location, target: null);
  } else if (const {
    'how do i get around buzz',
    'what screens are there',
    'where can you take me',
  }.contains(lower)) {
    intent = (action: HomeNavigationAction.guide, target: null);
  } else if (direct == null &&
      !reference &&
      !activeRequest &&
      selectedId == null &&
      clarifiedName == null &&
      !explicitChannel &&
      (spokenName == null || matchingChannels(spokenName).isEmpty) &&
      interpretNavigation != null &&
      allowInterpretation &&
      !informational &&
      input.length <= 2000) {
    progress.value = 'Checking your request…';
    try {
      intent = await interpretNavigation(
        request: input,
        screen: originalScreen,
        hasRecentLink: hasRecentLink,
        suggestedScreen: suggestion,
        cancelled: cancelled,
      );
    } catch (_) {
      // Local navigation and conversation still work offline.
    }
    if (!atOrigin()) return null;
  }
  final action = intent?.action;
  final answerInPlace =
      informational || action == HomeNavigationAction.answerInPlace;
  if (action == HomeNavigationAction.location) {
    final place = location != null ? '#$location' : originalScreen;
    await finishLocalAnswer(
      place == 'other'
          ? 'You’re in Buzz on your $deviceName. I can’t identify this view.'
          : 'You’re in Buzz on your $deviceName, on $place.',
    );
    return null;
  }
  if (action == HomeNavigationAction.guide) {
    final section = HomeDestination.sections[intent?.target];
    suggestedScreen.value = section;
    await finishLocalAnswer(
      section?.guide ??
          'Home has your briefing. Messages is on the left and Activity on the right. I can also open Agents, Search, your profile or Settings.',
    );
    return null;
  }
  HomeCommand? command =
      direct ??
      switch (action) {
        HomeNavigationAction.screen => (
          destination: HomeDestination.values.byName(intent!.target!),
          query: null,
        ),
        HomeNavigationAction.agent => (
          destination: HomeDestination.agents,
          query: intent!.target,
        ),
        HomeNavigationAction.back => (
          destination: HomeDestination.back,
          query: null,
        ),
        _ => null,
      };
  final refersBack =
      reference || action == HomeNavigationAction.referencedConversation;
  final findActiveConversation =
      activeRequest || action == HomeNavigationAction.activeConversation;
  final findConversation = action == HomeNavigationAction.findConversation;
  final channelName = action == HomeNavigationAction.channel
      ? _spokenChannelName('open ${intent!.target!.toLowerCase()}')
      : clarifiedName ?? spokenName;
  if (selectedId != null) {
    final selected = ref
        .read(channelsProvider.notifier)
        .channelById(selectedId);
    if (selected == null ||
        !matchingChannels(selected.name).any((c) => c.id == selectedId)) {
      await finishLocalAnswer('That channel is no longer available.');
      return null;
    }
    command = (destination: HomeDestination.channel, query: selectedId);
  } else if (command == null &&
      !answerInPlace &&
      !refersBack &&
      !findConversation &&
      !findActiveConversation &&
      channelName != null) {
    var matches = matchingChannels(channelName);
    if (matches.isEmpty &&
        channelName.isNotEmpty &&
        (explicitChannel ||
            action == HomeNavigationAction.channel ||
            interpretNavigation == null)) {
      progress.value = 'Finding the channel…';
      try {
        await ref
            .read(channelsProvider.notifier)
            .loadDirectoryForLookup()
            .timeout(const Duration(seconds: 4));
      } catch (_) {
        // Use any matching channels that arrived during the lookup.
      }
      if (!atOrigin()) return null;
      matches = matchingChannels(channelName);
    }
    if (matches.length == 1) {
      command = (
        destination: HomeDestination.channel,
        query: matches.single.id,
      );
    } else if (matches.isNotEmpty ||
        explicitChannel ||
        action == HomeNavigationAction.channel) {
      final options = matches.take(3);
      channelChoices.value = [for (final option in options) option.id];
      await finishLocalAnswer(
        matches.isEmpty
            ? 'I couldn’t find that channel here. What’s its exact name?'
            : 'Which channel? ${options.map((c) => c.name.replaceAll('-', ' dash ').replaceAll('_', ' underscore ')).join(', ')}?',
      );
      return null;
    }
  }

  return (
    command: command,
    action: refersBack
        ? HomeNavigationAction.referencedConversation
        : findActiveConversation
        ? HomeNavigationAction.activeConversation
        : action,
    channelName: channelName,
  );
}
