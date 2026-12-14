import 'dart:async';
import 'dart:convert';

import 'package:clock/clock.dart';
import 'package:nostr/nostr.dart' as nostr;

import '../../shared/crypto/event_signing.dart';
import '../../shared/crypto/nip44.dart';
import '../../shared/relay/relay.dart';

typedef HomePhoneOpen =
    Future<String> Function(
      String destination,
      String? target,
      bool Function() current,
    );

typedef HomePhoneRead =
    Future<String?> Function(String subject, bool Function() current);

/// The live exchange belongs to one published question on this device.
class HomePhoneTurn {
  HomePhoneTurn({
    required this.relay,
    required this.nsec,
    required this.owner,
    required this.bestie,
    required this.channel,
    required this.turn,
    required this.active,
    required this.open,
    required this.read,
  });
  final RelaySessionNotifier relay;
  final String nsec, owner, bestie, channel;
  final String? Function() turn;
  final bool Function() active;
  final HomePhoneOpen open;
  final HomePhoneRead read;

  Future<void Function()> subscribe() async {
    final key = getConversationKey(
      nostr.Nip19.decode(payload: nsec).data,
      bestie,
    );
    final signer = SignedEventRelay(session: relay, nsec: nsec);
    final completed = <String, Future<Map<String, String>>>{};
    var live = true;
    var navigating = false;
    Future<void> handle(NostrEvent event) async {
      final origin = turn();
      if (!live ||
          !active() ||
          origin == null ||
          event.kind != EventKind.agentObserverFrame ||
          event.pubkey != bestie ||
          event.content.length > 8192) {
        return;
      }
      bool tagged(String name, String value) {
        final tags = event.tags.where((t) => t.isNotEmpty && t.first == name);
        return tags.length == 1 &&
            tags.single.length == 2 &&
            tags.single[1] == value;
      }

      if (!tagged('p', owner) ||
          !tagged('agent', bestie) ||
          !tagged('frame', 'telemetry')) {
        return;
      }
      try {
        verifiedNostrEventFromJson(jsonEncode(event.toJson()));
        final frame = jsonDecode(nip44Decrypt(key, event.content));
        if (frame is! Map ||
            !const {'phone_open', 'phone_read'}.contains(frame['kind']) ||
            frame['turnId'] != origin ||
            frame['channelId'] != channel) {
          return;
        }
        final payload = frame['payload'];
        if (payload is! Map) return;
        final call = payload['requestId'],
            expires = payload['expiresAt'],
            destination = payload['destination'],
            target = payload['target'];
        if (call is! String ||
            call.isEmpty ||
            call.length > 128 ||
            expires is! int ||
            destination is! String ||
            (target != null &&
                (target is! String ||
                    target.length > (destination == 'detail' ? 2048 : 512))) ||
            expires - event.createdAt > 15) {
          return;
        }
        bool current() =>
            live &&
            active() &&
            turn() == origin &&
            clock.now().millisecondsSinceEpoch ~/ 1000 < expires;
        if (!current()) return;
        Future<Map<String, String>> execute() async {
          if (frame['kind'] == 'phone_read') {
            final snapshot = target == null
                ? await read(destination, current)
                : null;
            return snapshot == null
                ? {'status': 'unavailable'}
                : {'status': 'read', 'snapshot': snapshot};
          }
          if (navigating) return {'status': 'blocked'};
          navigating = true;
          try {
            return {
              'status': await open(destination, target as String?, current),
            };
          } finally {
            navigating = false;
          }
        }

        final result = await completed.putIfAbsent(call, () async {
          try {
            return await execute();
          } catch (_) {
            return {'status': 'unavailable'};
          }
        });
        if (!current()) return;
        await signer.submit(
          kind: EventKind.agentObserverFrame,
          tags: [
            ['p', bestie],
            ['agent', bestie],
            ['frame', 'control'],
            ['e', event.id],
          ],
          content: nip44Encrypt(
            key,
            jsonEncode({
              'type': 'phone_result',
              'turnId': origin,
              'requestId': call,
              ...result,
            }),
          ),
          mayPublish: () async => current(),
        );
      } catch (_) {
        // Malformed frames have no authority. A lost acknowledgement is unconfirmed at the host.
      }
    }

    try {
      final stop = await relay.subscribeWithStatus(
        NostrFilter(
          kinds: const [EventKind.agentObserverFrame],
          authors: [bestie],
          tags: {
            '#p': [owner],
          },
          limit: 0,
        ),
        (event) => unawaited(handle(event)),
        onStatusChanged: (_) {},
        resumeSince: false,
      );
      return () {
        live = false;
        stop();
        key.fillRange(0, key.length, 0);
      };
    } catch (_) {
      key.fillRange(0, key.length, 0);
      rethrow;
    }
  }
}
