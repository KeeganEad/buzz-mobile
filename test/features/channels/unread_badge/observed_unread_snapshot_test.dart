import 'package:buzz/features/channels/unread_badge/observed_unread_event.dart';
import 'package:flutter_test/flutter_test.dart';

ObservedUnreadEvent _event(String id) => makeObservedUnreadEvent(
  id: id,
  createdAt: 1,
  rootId: null,
  highPriority: false,
  channelType: 'stream',
  isThreadedReply: false,
);

void main() {
  test('a snapshot filters a channel only when it is read, once', () {
    final judged = <String>[];
    final snapshot = ObservedUnreadSnapshot(
      {
        'a': {'1': _event('1'), '2': _event('2')},
        'b': {'3': _event('3')},
      },
      (_) => 0,
      admit: (channelId, events) {
        judged.add(channelId);
        return {
          for (final entry in events.entries)
            if (entry.key != '2') entry.key: entry.value,
        };
      },
    );
    // Listing channels, or a memo that skips them, judges nothing.
    expect(snapshot.keys, ['a', 'b']);
    expect(snapshot.containsKey('a'), isTrue);
    expect(judged, isEmpty);

    expect(snapshot['a']!.keys, ['1']);
    expect(snapshot['a']!.keys, ['1']);
    expect(judged, ['a']);
    expect(snapshot['missing'], isNull);
    expect(() => snapshot['a']!['x'] = _event('x'), throwsUnsupportedError);
  });

  test('what was worked out from a channel goes when its evidence does', () {
    final revisions = ObservedUnreadRevisions();
    revisions.derived
      ..['a'] = 'a judged'
      ..['b'] = 'b judged';
    // A change or clear of one channel's evidence drops its entry only.
    revisions.touch('a');
    expect(revisions.derived.keys, ['b']);
    // Dispose, sign-out and a community switch touch every channel.
    revisions.touchAll();
    expect(revisions.derived, isEmpty);
  });
}
