import 'dart:convert';

import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'home_direct_nova.dart';

enum HomeNavigationAction {
  answerInPlace,
  guide,
  location,
  screen,
  channel,
  agent,
  referencedConversation,
  activeConversation,
  findConversation,
  back,
}

enum HomeDestination {
  home('Home shows today’s briefing for this community.'),
  messages(
    'Messages lists channels and direct chats. Pull in from the left on Home.',
  ),
  activity(
    'Activity is your inbox for mentions and replies. Pull in from the right on Home.',
  ),
  agents(
    'Agents lists the community’s agents. Open an agent’s profile to choose your Bestie.',
  ),
  search('Search finds messages across the community.'),
  profile('Profile shows your own Buzz identity in this community.'),
  settings(
    'Settings has your profile controls, Home voice and connection preferences.',
  ),
  channel(null),
  message(null),
  back(null);

  const HomeDestination(this.guide);
  final String? guide;

  static final sections = {
    for (final destination in values)
      if (destination.guide != null) destination.name: destination,
  };
}

typedef HomeNavigationIntent = ({HomeNavigationAction action, String? target});
typedef HomeNavigationInterpreter =
    Future<HomeNavigationIntent?> Function({
      required String request,
      required String screen,
      required bool hasRecentLink,
      required HomeDestination? suggestedScreen,
      required Future<void> cancelled,
    });

final homeNavigationInterpreterProvider = Provider<HomeNavigationInterpreter?>((
  ref,
) {
  final credential = ref.watch(homeNovaKeyProvider);
  if (credential == null) return null;
  return ({
    required request,
    required screen,
    required hasRecentLink,
    required suggestedScreen,
    required cancelled,
  }) async {
    final result = await credential.requestResponses({
      'model': 'gpt-4.1-mini',
      'store': false,
      'max_output_tokens': 160,
      'parallel_tool_calls': false,
      'temperature': 0,
      'tool_choice': 'required',
      'instructions':
          '''
You handle voice navigation inside Buzz on an iPhone in the active community. Humans and agents talk in channels, DMs and threads. Channel and agent names are resolved live by the app, even when absent from this list. A channel explicitly named after a section is still a channel. The bee is available over the current screen. A canvas is a temporary visual over that screen. These are the available sections:
${HomeDestination.sections.values.map((section) => '- ${section.name}: ${section.guide}').join('\n')}

Classify the user's intent with one tool call. Choose the first applicable rule.
1. answerInPlace: a content question, summary, lookup, command quoted in speech, uncertain intent, or anything outside supported navigation. Even if a section or channel is named, questions about what is in it are ALWAYS answerInPlace. Examples: "What's happening in messages?", "Catch me up in #design", "Who mentioned me?", "What's the latest in Activity?". Never change a setting, send, post, or act outside Buzz.
2. location: asking which screen or device the user is on. guide: asking how to use the app, where to find a feature, or what a section does. Target a section or null for an overview. "Where can I check mentions?" means guide activity. These actions never move the user.
3. An explicitly named channel or agent takes precedence over a section. "Open the channel called Settings" means channel Settings. Otherwise use screen for requests to go to a section, including wanting or needing the page for a purpose. "I want the place where I can look things up" means screen search. "Take me back to the main screen" means screen home. A named destination always wins over back. Use back ONLY for one level with no destination.
4. For an explicit request to go there, use screen with suggested_screen if present. Use referencedConversation to open a recent link. Use agent to open a named agent profile, channel to open a named channel, activeConversation for a busy conversation, and findConversation for a conversation described by topic, person, or reference without a link. Never invent IDs or URLs.
''',
      'input': jsonEncode({
        'screen': screen,
        'has_recent_buzz_link': hasRecentLink,
        if (suggestedScreen != null) 'suggested_screen': suggestedScreen.name,
        'request': request,
      }),
      'tools': [
        {
          'type': 'function',
          'name': 'navigate',
          'description':
              'Classify every request. Default to answerInPlace for ordinary questions.',
          'strict': true,
          'parameters': {
            'type': 'object',
            'additionalProperties': false,
            'required': ['action', 'target'],
            'properties': {
              'action': {
                'type': 'string',
                'enum': HomeNavigationAction.values
                    .map((action) => action.name)
                    .toList(),
              },
              'target': {
                'type': ['string', 'null'],
                'description':
                    'For screen or a specific guide, one of ${HomeDestination.sections.keys.join(', ')}. For channel or agent, the name as stated by the user. Otherwise null.',
              },
            },
          },
        },
      ],
    }, cancelled);
    if (result case {
      'status': 'completed',
      'output': final List<Object?> output,
    }) {
      final calls = output.whereType<Map<String, Object?>>().where(
        (item) => item['type'] == 'function_call',
      );
      if (calls.singleOrNull case {
        'name': 'navigate',
        'arguments': final String args,
      }) {
        if (jsonDecode(args) case {
          'action': final String name,
          'target': final String? rawTarget,
        }) {
          final action = HomeNavigationAction.values.asNameMap()[name];
          if (action == null) return null;
          final target = rawTarget?.trim();
          return switch (action) {
            HomeNavigationAction.guide when target == null => (
              action: action,
              target: null,
            ),
            HomeNavigationAction.guide || HomeNavigationAction.screen =>
              HomeDestination.sections.containsKey(target)
                  ? (action: action, target: target)
                  : null,
            HomeNavigationAction.channel || HomeNavigationAction.agent =>
              target != null && target.isNotEmpty && target.length <= 128
                  ? (action: action, target: target)
                  : null,
            _ => (action: action, target: null),
          };
        }
      }
    }
    return null;
  };
});
