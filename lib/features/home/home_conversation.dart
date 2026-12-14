import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

import '../../shared/http/app_http_client.dart';
import 'home_direct_nova.dart';

enum HomeConversationAction {
  reply,
  clarify,
  briefing,
  inboxBrief,
  recentActivity,
  messages,
  activity,
  agents,
  search,
}

typedef HomeConversationMessage = ({String role, String content});
typedef HomeConversationReply = ({
  HomeConversationAction action,
  String text,
  String? query,
});
typedef HomeLookup = ({HomeConversationAction action, String? query});
typedef HomeLookupResult = ({
  HomeLookup lookup,
  String overview,
  List<String> excerpts,
});

/// The development build enables excerpts only for an approved account setup.
final homeShareRelayContextProvider = Provider<bool>(
  (_) => const bool.fromEnvironment('BUZZ_HOME_SHARE_RELAY_CONTEXT'),
);

typedef HomeConversationResponder =
    Future<HomeConversationReply> Function(
      List<HomeConversationMessage> messages,
      Future<void> cancelled, {
      HomeLookup? previousLookup,
      HomeLookupResult? result,
    });
typedef HomeNovaSpeech =
    Stream<List<int>> Function(String text, Future<void> cancelled);

enum HomeConversationFailure implements Exception {
  permission(
    'Allow Buzz in iPhone Settings under Local Network, then try again.',
  ),
  connection(
    'I couldn’t reach the voice service. Check that your Mac and iPhone are on the same Wi-Fi.',
  ),
  certificate('I couldn’t verify the voice service’s connection.'),
  timeout('The voice service took too long to answer.'),
  unavailable('OpenAI couldn’t answer just now. Try again.'),
  invalidReply('I couldn’t use the reply from the voice service.');

  const HomeConversationFailure(this.message);
  final String message;
}

final _homeVoiceEndpointProvider = Provider<Uri?>((ref) {
  if (ref.watch(homeDirectNovaEnabledProvider)) return null;
  final endpoint = Uri.tryParse(
    const String.fromEnvironment('BUZZ_HOME_CONVERSATION_URL'),
  );
  if (endpoint == null ||
      endpoint.scheme != 'https' ||
      !endpoint.hasAuthority ||
      endpoint.userInfo.isNotEmpty) {
    return null;
  }
  return endpoint;
});

/// The configured HTTPS service holds the OpenAI credential server-side.
final homeConversationProvider = Provider<HomeConversationResponder?>((ref) {
  final endpoint = ref.watch(_homeVoiceEndpointProvider);
  if (endpoint == null) return null;
  return (messages, cancelled, {previousLookup, result}) async {
    http.Client? client;
    try {
      final transport = client = _openVoiceClient(endpoint);
      final request = _voicePost(endpoint, {
        'messages': [
          for (final message in messages)
            {'role': message.role, 'content': message.content},
        ],
        if (previousLookup != null)
          'previous_lookup': _lookupJson(previousLookup),
        if (result != null)
          'lookup_result': {
            ..._lookupJson(result.lookup),
            'overview': result.overview,
            if (ref.read(homeShareRelayContextProvider))
              'excerpts': result.excerpts,
          },
      }, cancelled);
      final response = await transport
          .send(request)
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 25));
      if (response.statusCode >= 500) {
        throw HomeConversationFailure.unavailable;
      }
      if (response.statusCode != 200 || response.bodyBytes.length > 8192) {
        throw HomeConversationFailure.invalidReply;
      }
      final payload = jsonDecode(utf8.decode(response.bodyBytes));
      if (payload case {
        'action': final String name,
        'text': final String text,
        'query': final String? query,
      }) {
        final action = HomeConversationAction.values.byName(name);
        final cleaned = query?.trim();
        if (text.length <= 1000 &&
            (action != HomeConversationAction.search ||
                (cleaned != null &&
                    cleaned.isNotEmpty &&
                    cleaned.length <= 256)) &&
            ((action != HomeConversationAction.reply &&
                    action != HomeConversationAction.clarify) ||
                text.trim().isNotEmpty)) {
          if (action == HomeConversationAction.agents &&
              cleaned != null &&
              (cleaned.isEmpty || cleaned.length > 100)) {
            throw HomeConversationFailure.invalidReply;
          }
          return (action: action, text: text.trim(), query: cleaned);
        }
      }
      throw HomeConversationFailure.invalidReply;
    } on TlsException {
      throw HomeConversationFailure.certificate;
    } on SocketException catch (error) {
      if (error.osError?.errorCode case 1 || 13) {
        throw HomeConversationFailure.permission;
      }
      throw HomeConversationFailure.connection;
    } on TimeoutException {
      throw HomeConversationFailure.timeout;
    } on FormatException {
      throw HomeConversationFailure.invalidReply;
    } on http.ClientException {
      throw HomeConversationFailure.connection;
    } finally {
      client?.close();
    }
  };
});

Map<String, Object?> _lookupJson(HomeLookup lookup) => {
  'action': lookup.action.name,
  'query': lookup.query,
};

final homeNovaSpeechProvider = Provider<HomeNovaSpeech?>((ref) {
  if (ref.watch(homeDirectNovaEnabledProvider)) {
    final key = ref.watch(homeNovaKeyProvider);
    return key?.speak;
  }
  final conversation = ref.watch(_homeVoiceEndpointProvider);
  if (conversation == null) return null;
  final endpoint = conversation.resolve('speech');
  return (text, cancelled) async* {
    final client = _openVoiceClient(endpoint);
    try {
      const timeout = Duration(seconds: 5);
      final response = await client
          .send(_voicePost(endpoint, {'text': text}, cancelled))
          .timeout(timeout);
      if (response.statusCode != 200 ||
          response.headers['content-type'] != 'application/octet-stream') {
        throw HomeConversationFailure.unavailable;
      }
      yield* response.stream.timeout(timeout);
    } finally {
      client.close();
    }
  };
});

http.AbortableRequest _voicePost(
  Uri endpoint,
  Map<String, Object?> payload,
  Future<void> cancelled,
) {
  const token = String.fromEnvironment('BUZZ_HOME_CONVERSATION_TOKEN');
  return http.AbortableRequest('POST', endpoint, abortTrigger: cancelled)
    ..followRedirects = false
    ..headers.addAll({
      'Content-Type': 'application/json',
      if (token.isNotEmpty) 'Authorization': 'Bearer $token',
    })
    ..body = jsonEncode(payload);
}

http.Client _openVoiceClient(Uri endpoint) {
  const certificate = String.fromEnvironment('BUZZ_HOME_CONVERSATION_CERT');
  return certificate.isEmpty
      ? newAppHttpClient()
      : _clientWithPinnedCertificate(endpoint, base64Decode(certificate));
}

http.Client _clientWithPinnedCertificate(Uri endpoint, List<int> certificate) {
  // The development bridge uses one self-signed certificate for this origin.
  // Match its exact bytes instead of importing a platform-specific trust store.
  final client = HttpClient(context: SecurityContext(withTrustedRoots: false))
    ..connectionTimeout = const Duration(seconds: 3)
    ..badCertificateCallback = (presented, host, port) {
      final now = DateTime.now();
      return host == endpoint.host &&
          port == endpoint.port &&
          now.isAfter(presented.startValidity) &&
          now.isBefore(presented.endValidity) &&
          listEquals(presented.der, certificate);
    };
  return IOClient(client);
}
