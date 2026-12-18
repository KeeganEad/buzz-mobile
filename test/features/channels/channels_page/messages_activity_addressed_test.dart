import 'package:buzz/features/channels/channels_page/messages_activity.dart';
import 'package:buzz/shared/activity/feed_item.dart';
import 'package:flutter_test/flutter_test.dart';

final _root = 'a' * 64;
final _parent = 'b' * 64;

FeedItem _item(String category, {List<List<String>> tags = const []}) =>
    FeedItem(
      id: 'event',
      kind: 9,
      pubkey: 'alice',
      content: 'hi',
      createdAt: 1,
      channelId: 'dm',
      channelName: 'DM',
      tags: [
        ['h', 'dm'],
        ...tags,
      ],
      category: category,
    );

void main() {
  test('one addressed rule: a mention, or a plain DM message not muted', () {
    final plain = _item('activity');
    final reply = _item(
      'activity',
      tags: [
        ['e', _root, '', 'root'],
        ['e', _parent, '', 'reply'],
      ],
    );
    expect(isAddressedUnread(_item('mention'), isDm: false), isTrue);
    expect(
      isAddressedUnread(_item('mention'), isDm: true, muted: true),
      isTrue,
    );
    expect(isAddressedUnread(plain, isDm: true), isTrue);
    // A muted DM's own posts stay quiet; a thread reply is a thread's.
    expect(isAddressedUnread(plain, isDm: true, muted: true), isFalse);
    expect(isAddressedUnread(reply, isDm: true), isFalse);
    expect(isAddressedUnread(plain, isDm: false), isFalse);
  });
}
