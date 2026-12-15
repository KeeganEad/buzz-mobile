import 'dart:async';
import 'dart:convert';

import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/relay/relay_author_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Config extends RelayConfigNotifier {
  @override
  RelayConfig build() => const RelayConfig(baseUrl: 'wss://relay.example');
}

void main() {
  final relay = 'e' * 64;

  // The relay's key comes only from NIP-11 `self`; anything else leaves
  // member lists unverifiable, so reads that need it fail.
  for (final (info, expected) in <(Map<String, Object?>, String?)>[
    ({'self': relay, 'pubkey': 'a' * 64}, relay),
    ({'pubkey': 'a' * 64}, null),
    ({'self': 'not-a-key'}, null),
  ]) {
    test('NIP-11 $info gives ${expected ?? 'no signer'}', () async {
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          relayConfigProvider.overrideWith(_Config.new),
          relayInformationClientProvider.overrideWithValue(
            MockClient((_) async => http.Response(jsonEncode(info), 200)),
          ),
        ],
      );
      addTearDown(container.dispose);
      final read = container.read(relaySignerProvider.future);
      if (expected == null) {
        await expectLater(read, throwsA(isA<RelaySignerUnavailable>()));
      } else {
        expect(await read, expected);
      }
    });
  }

  // NIP-MA is on only when NIP-11 lists its extension, and never for a relay
  // whose key is unknown: then the read fails, so a membership read can't
  // take "no extension" for an answer and purge on it.
  for (final (info, expected) in <(Map<String, Object?>, bool?)>[
    (
      {
        'self': relay,
        'supported_extensions': ['buzz-gif', 'buzz-membership-authority'],
      },
      true,
    ),
    (
      {
        'self': relay,
        'supported_extensions': ['buzz-gif'],
      },
      false,
    ),
    (
      {'self': relay, 'supported_extensions': 'buzz-membership-authority'},
      false,
    ),
    ({'self': relay}, false),
    (
      {
        'supported_extensions': ['buzz-membership-authority'],
      },
      null,
    ),
  ]) {
    test(
      'NIP-11 $info ${expected == null ? 'fails' : 'gives $expected'}',
      () async {
        final container = ProviderContainer(
          retry: (_, _) => null,
          overrides: [
            relayConfigProvider.overrideWith(_Config.new),
            relayInformationClientProvider.overrideWithValue(
              MockClient((_) async => http.Response(jsonEncode(info), 200)),
            ),
          ],
        );
        addTearDown(container.dispose);
        final read = readRosterTrust(container.read(Provider((ref) => ref)));
        if (expected == null) {
          await expectLater(read, throwsA(isA<RelaySignerUnavailable>()));
        } else {
          final trust = await read;
          expect(trust.relay, relay);
          expect(trust.supported, expected);
        }
      },
    );
  }

  // A failed NIP-11 read must fail the member list read now and must not
  // stick: the next read asks the relay again. Default retry, as in the app.
  for (final (label, first) in <(String, Future<http.Response> Function())>[
    ('a 503', () async => http.Response('', 503)),
    ('a reply without self', () async => http.Response('{}', 200)),
    ('a dropped connection', () => throw http.ClientException('dropped')),
  ]) {
    test('after $label, the next read asks the relay again', () async {
      var calls = 0;
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_Config.new),
          relayInformationClientProvider.overrideWithValue(
            MockClient((_) async {
              calls++;
              if (calls == 1) return first();
              return http.Response(jsonEncode({'self': relay}), 200);
            }),
          ),
        ],
      );
      addTearDown(container.dispose);
      // A reader's Ref, as the member list reads have.
      final reader = Provider((ref) => ref);
      Future<String> read() => readRelaySigner(
        container.read(reader),
      ).timeout(const Duration(seconds: 5));

      if (calls == 0 && label != 'a dropped connection') {
        await expectLater(read(), throwsA(isA<RelaySignerUnavailable>()));
      } else {
        // A transport error is retried by the NIP-11 read itself.
        expect(await read(), relay);
      }
      expect(await read(), relay);
      expect(calls, 2);
    });
  }

  // The signer is already known (here, from an earlier read), but the NIP-11
  // document it came from has to be read again and fails: answering "no
  // extension" would hide every authority channel, so the read fails, and the
  // next one asks again.
  test(
    'a refused NIP-11 read does not read as a relay without NIP-MA',
    () async {
      var calls = 0;
      final container = ProviderContainer(
        overrides: [
          relayConfigProvider.overrideWith(_Config.new),
          relaySignerProvider.overrideWith((ref) async => relay),
          relayInformationClientProvider.overrideWithValue(
            MockClient((_) async {
              calls++;
              if (calls == 1) return http.Response('', 503);
              return http.Response(
                jsonEncode({
                  'self': relay,
                  'supported_extensions': ['buzz-membership-authority'],
                }),
                200,
              );
            }),
          ),
        ],
      );
      addTearDown(container.dispose);
      final reader = Provider((ref) => ref);
      Future<RosterTrust> read() => readRosterTrust(
        container.read(reader),
      ).timeout(const Duration(seconds: 5));
      await expectLater(read(), throwsA(isA<RelaySignerUnavailable>()));
      expect((await read()).supported, isTrue);
      expect(calls, 2);
    },
  );

  test('a failure seen by a reader that has gone does not stick', () async {
    var calls = 0;
    final firstReply = Completer<http.Response>();
    final container = ProviderContainer(
      overrides: [
        relayConfigProvider.overrideWith(_Config.new),
        relayInformationClientProvider.overrideWithValue(
          MockClient((_) async {
            calls++;
            if (calls == 1) return firstReply.future;
            return http.Response(jsonEncode({'self': relay}), 200);
          }),
        ),
      ],
    );
    addTearDown(container.dispose);
    // A members sheet closed while NIP-11 is still answering.
    final closing = Provider.autoDispose((ref) => ref);
    final open = container.listen(closing, (_, _) {});
    final read = readRelaySigner(open.read());
    open.close();
    await container.pump();
    firstReply.complete(http.Response('', 503));
    await expectLater(read, throwsA(anything));

    final reader = Provider((ref) => ref);
    expect(
      await readRelaySigner(
        container.read(reader),
      ).timeout(const Duration(seconds: 5)),
      relay,
    );
    expect(calls, 2);
  });

  test('only the relay signs a member list', () {
    NostrEvent list(String author, {int kind = 39002}) => NostrEvent(
      id: 'c' * 64,
      pubkey: author,
      createdAt: 1,
      kind: kind,
      tags: const [
        ['d', 'channel'],
      ],
      content: '',
      sig: 'sig',
    );
    expect(isMemberListSignedBy(list(relay), relay), isTrue);
    expect(isMemberListSignedBy(list('b' * 64), relay), isFalse);
    expect(isMemberListSignedBy(list(relay, kind: 39000), relay), isFalse);
  });
}
