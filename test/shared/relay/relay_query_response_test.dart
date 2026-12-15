import 'dart:convert';

import 'package:buzz/shared/relay/nostr_models.dart';
import 'package:buzz/shared/relay/relay_query_response.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;

void main() {
  test('events decoded off the UI isolate arrive with their thread '
      'reference already read', () async {
    final parent = 'a' * 64;
    final root = 'b' * 64;
    Map<String, Object> event(String id, List<List<String>> tags) => {
      'id': id,
      'pubkey': 'd' * 64,
      'created_at': 1,
      'kind': EventKind.streamMessage,
      'tags': tags,
      'content': '',
      'sig': '',
    };
    final response = http.Response(
      jsonEncode([
        event('c' * 64, [
          ['h', 'channel'],
          ['e', root.toUpperCase(), '', 'root'],
          ['e', parent, '', 'reply'],
        ]),
        event('e' * 64, [
          ['h', 'channel'],
        ]),
      ]),
      200,
      headers: {'content-type': 'application/json'},
    );

    final events = await decodeRelayQueryResponse(response);
    // Tags never change after an event is built. Dropping the markers here
    // shows the reference was read in the decode isolate, before this one
    // could read it.
    for (final event in events) {
      event.tags.removeWhere((tag) => tag.first == 'e');
    }

    expect(events.map((e) => e.threadReference), [
      (parentId: parent, rootId: root),
      (parentId: null, rootId: null),
    ]);
  });
}
