import 'package:buzz/shared/relay/buzz_v1/activity_api.dart';
import 'package:buzz/shared/relay/buzz_v1/activity_store.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_buzz_v1_relay.dart';
import 'memory_activity_storage.dart';

void main() {
  for (final (request, count, removals, valid) in [
    ('first', 501, 0, false),
    ('before', 501, 0, false),
    ('before reset', 0, 0, false),
    ('first', 0, 1, false),
    ('before', 0, 1, false),
    ('since', 1001, 0, false),
    ('since', 0, 1001, false),
    ('since', 1000, 1000, true),
  ]) {
    test(
      'refresh cached rows with $request: $count rows, $removals removals',
      () async {
        final storage = MemoryActivityStorage();
        storage.saved = SavedActivity(
          rows: [parseActivityRow(channelRow('cached', at: 1))!],
          marker: '3.0',
        );
        final delta = request == 'since';
        final store = ActivityStore(
          storage: storage,
          read: ({since, before}) async {
            if ((since != null && !delta) ||
                (before != null && request == 'before reset')) {
              return const ActivityPage(rows: [], removed: [], reset: true);
            }
            final more = before == null && request.startsWith('before');
            return ActivityPage(
              rows: [
                for (var i = 0; i < (more ? 1 : count); i++)
                  parseActivityRow(channelRow('fresh$i', at: i + 2))!,
              ],
              removed: [
                if (!more)
                  for (var i = 0; i < removals; i++) 'channel:gone$i',
              ],
              marker: '4.0',
              totals: const ActivityTotals(
                channel: 0,
                dm: 0,
                solo: 0,
                thread: 0,
                mention: 0,
              ),
              next: more ? '1' : null,
            );
          },
        );
        addTearDown(store.dispose);
        await store.sync();
        expect(
          store.state.status,
          valid ? ActivityStatus.ready : ActivityStatus.stale,
        );
        expect(store.state.rows, contains('channel:cached'));
        expect(store.state.rows.length, valid ? count + 1 : 1);
        expect(
          storage.saved!.marker,
          valid
              ? '4.0'
              : delta
              ? '3.0'
              : '',
        );
      },
    );
  }
}
