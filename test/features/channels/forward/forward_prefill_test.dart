import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/forward/forward_prefill.dart';
import 'package:flutter_test/flutter_test.dart';

const _me = 'aa11';

Channel _channel({
  String type = 'stream',
  String visibility = 'private',
  String createdBy = _me,
  List<String> labels = const [],
}) => Channel(
  id: 'c1',
  name: 'chat',
  channelType: type,
  labels: labels,
  visibility: visibility,
  description: '',
  createdBy: createdBy,
  createdAt: DateTime(2026),
  memberCount: 2,
);

void main() {
  // Reading the viewer's Solo list after a reconnect refetches it, so only a
  // chat that could be an old mobile Solo chat may read it.
  group('forwardIsPersonalChat reads the Solo list only for', () {
    late int reads;
    List<String> legacy() {
      reads++;
      return const ['c1'];
    }

    setUp(() => reads = 0);

    test('an unmarked private stream the viewer created', () {
      expect(forwardIsPersonalChat(_channel(), _me, legacy), isTrue);
      expect(reads, 1);
    });

    test('and never for any other destination', () {
      final others = {
        'your Solo chat': (_channel(labels: const ['buzz.solo']), true),
        'someone else\'s Solo chat': (
          _channel(labels: const ['buzz.solo'], createdBy: 'bb22'),
          false,
        ),
        'someone else\'s stream': (_channel(createdBy: 'bb22'), false),
        'an open stream': (_channel(visibility: 'open'), false),
        'a DM': (_channel(type: 'dm'), false),
        'a forum': (_channel(type: 'forum'), false),
      };
      for (final MapEntry(key: name, value: (channel, personal))
          in others.entries) {
        expect(
          forwardIsPersonalChat(channel, _me, legacy),
          personal,
          reason: name,
        );
      }
      expect(reads, 0);
    });
  });
}
