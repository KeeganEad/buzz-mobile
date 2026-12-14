import 'package:clock/clock.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:buzz/shared/relay/client_stamp.dart';
import 'package:uuid/uuid.dart';

void main() {
  String tag(ClientStamp stamp, String name) =>
      stamp.tags.singleWhere((t) => t.first == name)[1];

  ClientStamp at(int ms) => withClock(
    Clock.fixed(DateTime.fromMillisecondsSinceEpoch(ms)),
    ClientStamp.now,
  );

  test('splits the send time into seconds and a millisecond offset', () {
    final stamp = at(1700000000123);
    expect(stamp.createdAt, 1700000000);
    expect(tag(stamp, 'ms'), '123');
  });

  test('writes the millisecond offset as a canonical 0-999 string', () {
    expect(tag(at(1700000000000), 'ms'), '0');
    expect(tag(at(1700000000007), 'ms'), '7');
    expect(tag(at(1700000000999), 'ms'), '999');
  });

  test('carries a fresh v4 client-id each time', () {
    final a = tag(at(1700000000123), 'client-id');
    final b = tag(at(1700000000123), 'client-id');
    expect(Uuid.isValidUUID(fromString: a), isTrue);
    expect(a[14], '4');
    expect(a, isNot(b));
  });

  test('fill keeps a client-id the tags already carry', () {
    expect(
      at(1700000000123).fill([
        ['h', 'channel'],
        ['client-id', 'row'],
      ]),
      [
        ['h', 'channel'],
        ['client-id', 'row'],
        ['ms', '123'],
      ],
    );
  });

  test('restamp keeps the client-id and replaces a stale ms', () {
    final tags = [
      ['h', 'channel'],
      ['client-id', 'kept'],
      ['ms', '900'],
    ];
    expect(at(1700000000100).restamp(tags), [
      ['h', 'channel'],
      ['client-id', 'kept'],
      ['ms', '100'],
    ]);
  });

  test('restamp stamps a message signed before stamps existed', () {
    final tags = at(1700000000042).restamp([
      ['h', 'channel'],
    ]);
    expect(tags.first, ['h', 'channel']);
    expect(Uuid.isValidUUID(fromString: tags[1][1]), isTrue);
    expect(tags.last, ['ms', '42']);
  });
}
