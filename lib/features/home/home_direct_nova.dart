import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show StringCharacters;
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;

import '../../shared/http/app_http_client.dart';
import '../../shared/relay/relay.dart' show myPubkeyProvider;
import '../../shared/storage/secure_storage.dart';

final homeDirectNovaEnabledProvider = Provider<bool>(
  (_) =>
      const bool.fromEnvironment('BUZZ_HOME_DIRECT_NOVA') &&
      !kIsWeb &&
      defaultTargetPlatform == TargetPlatform.iOS,
);

final homeNovaKeyProvider = Provider<HomeNovaKey?>((ref) {
  if (!ref.watch(homeDirectNovaEnabledProvider)) return null;
  final viewer = ref.watch(myPubkeyProvider);
  return viewer == null ? null : HomeNovaKey._(viewer);
});

final homeNovaConfiguredProvider = FutureProvider<bool>((ref) async {
  final key = ref.watch(homeNovaKeyProvider);
  return key != null && await key.configured();
});

/// A personal OpenAI credential, scoped to this Buzz identity on this device.
class HomeNovaKey {
  HomeNovaKey._(String pubkey) : _slot = 'buzz.home.nova.v1.$pubkey';

  final String _slot;

  Future<bool> configured() => accountSecureStorage.containsKey(key: _slot);

  Future<void> save(String key) =>
      accountSecureStorage.write(key: _slot, value: key.trim());

  Future<void> remove() => accountSecureStorage.delete(key: _slot);

  Future<Object?> requestResponses(
    Map<String, Object?> body,
    Future<void> cancelled,
  ) async {
    final key = await accountSecureStorage.read(key: _slot);
    if (key == null || key.isEmpty) return null;
    final client = newAppHttpClient();
    try {
      final response = await client
          .send(_request('/v1/responses', key, body, cancelled))
          .then(http.Response.fromStream)
          .timeout(const Duration(seconds: 5));
      return response.statusCode == 200 && response.bodyBytes.length <= 8192
          ? jsonDecode(utf8.decode(response.bodyBytes))
          : null;
    } finally {
      client.close();
    }
  }

  http.AbortableRequest _request(
    String path,
    String key,
    Map<String, Object?> body,
    Future<void> cancelled,
  ) =>
      http.AbortableRequest(
          'POST',
          Uri.https('api.openai.com', path),
          abortTrigger: cancelled,
        )
        ..followRedirects = false
        ..headers.addAll({
          'Content-Type': 'application/json',
          'Authorization': 'Bearer $key',
        })
        ..body = jsonEncode(body);

  Stream<List<int>> speak(String text, Future<void> cancelled) async* {
    final key = await accountSecureStorage.read(key: _slot);
    if (key == null || key.isEmpty) {
      throw StateError('Nova is not configured.');
    }
    final request = _request('/v1/audio/speech', key, {
      'model': 'gpt-4o-mini-tts',
      'voice': 'nova',
      'input': text.characters.take(1000).toString(),
      'instructions':
          'Talk to one person in a warm, relaxed voice. Start promptly, '
          'use natural emphasis and short pauses, and keep a light, conversational pace.',
      'response_format': 'pcm',
    }, cancelled);
    final client = newAppHttpClient();
    try {
      final response = await client
          .send(request)
          .timeout(const Duration(seconds: 12));
      if (response.statusCode != 200) {
        throw StateError('OpenAI speech request failed.');
      }
      yield* response.stream.timeout(const Duration(seconds: 8));
    } finally {
      client.close();
    }
  }
}
