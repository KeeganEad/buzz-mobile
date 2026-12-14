import 'package:clock/clock.dart';
import 'package:flutter/material.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import '../../shared/me/me_sync.dart';
import '../../shared/relay/relay.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/buzz_sheet_header.dart';
import '../channels/channel.dart';
import '../channels/channels_provider.dart';
import '../channels/message_content/preview_text.dart';
import 'network_brief.dart';

enum HomeActivityRange {
  today('Today'),
  thisWeek('This week');

  const HomeActivityRange(this.label);
  final String label;

  DateTime start(DateTime now) => DateTime(
    now.year,
    now.month,
    now.day - (this == thisWeek ? now.weekday - DateTime.monday : 0),
  );
}

typedef HomeActivityView = ({HomeActivityRange range, String? channelId});
typedef RankedChannel = ({Channel channel, List<NostrEvent> messages});
typedef HomeActivity = ({List<RankedChannel> channels, bool capped});

/// Uses the same community and visibility rules as the Top Channels canvas.
Set<String> homeTeamChannelIds(List<Channel> channels, List<String> solo) => {
  for (final channel in channels)
    if (channel.isMember &&
        !channel.isArchived &&
        !channel.isDm &&
        !channel.isSoloChat(solo))
      channel.id,
};

/// Returns the latest channel with messages from at least two participants.
String? latestConversationChannel(List<NostrEvent> events) {
  final firstAuthor = <String, String>{};
  final latest = <String, int>{};
  final conversations = <String>{};
  for (final event in events) {
    final channel = event.channelId!;
    final author = firstAuthor.putIfAbsent(channel, () => event.pubkey);
    if (author != event.pubkey) conversations.add(channel);
    if (event.createdAt > (latest[channel] ?? -1)) {
      latest[channel] = event.createdAt;
    }
  }
  String? selected;
  for (final channel in conversations) {
    if (selected == null ||
        latest[channel]! > latest[selected]! ||
        (latest[channel] == latest[selected] &&
            channel.compareTo(selected) < 0)) {
      selected = channel;
    }
  }
  return selected;
}

final homeActivityProvider = FutureProvider.autoDispose
    .family<HomeActivity, HomeActivityRange>((ref, range) async {
      ref.watch(relayConfigProvider);
      final relay = ref.read(relaySessionProvider.notifier);
      final legacySolo =
          ref.read(meGroupsProvider).asData?.value.channels ?? const <String>[];
      final inventory = await ref.read(channelsProvider.future);
      final ids = homeTeamChannelIds(inventory, legacySolo);
      final channels = {for (final channel in inventory) channel.id: channel};
      if (!ref.mounted) {
        return (channels: const <RankedChannel>[], capped: false);
      }
      final now = clock.now().toLocal();
      final sample = await readNetworkMessages(
        relay,
        from: range.start(now),
        until: now,
        channels: ids,
      );
      final grouped = <String, List<NostrEvent>>{};
      for (final event in sample.events) {
        grouped.putIfAbsent(event.channelId!, () => []).add(event);
      }
      final ranked =
          [
            for (final MapEntry(key: id, value: messages) in grouped.entries)
              (channel: channels[id]!, messages: messages),
          ]..sort((a, b) {
            final count = b.messages.length.compareTo(a.messages.length);
            if (count != 0) return count;
            final name = a.channel.name.compareTo(b.channel.name);
            return name == 0 ? a.channel.id.compareTo(b.channel.id) : name;
          });
      return (channels: ranked.take(3).toList(), capped: sample.capped);
    }, retry: (_, _) => null);

class HomeActivityDetail extends ConsumerWidget {
  const HomeActivityDetail({
    required this.view,
    required this.onChange,
    required this.onClose,
    super.key,
  });

  final HomeActivityView view;
  final ValueChanged<HomeActivityView> onChange;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final activity = ref.watch(homeActivityProvider(view.range));
    final selected = activity.asData?.value.channels
        .where((row) => row.channel.id == view.channelId)
        .firstOrNull;
    return SafeArea(
      child: Column(
        children: [
          BuzzSheetHeader(
            title: selected?.channel.name ?? 'Top Channels',
            onClose: onClose,
          ),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(
                Grid.gutter,
                Grid.gutter,
                Grid.gutter,
                Grid.xxl + Grid.sm,
              ),
              children: [
                if (selected == null)
                  SegmentedButton<HomeActivityRange>(
                    segments: [
                      for (final range in HomeActivityRange.values)
                        ButtonSegment(value: range, label: Text(range.label)),
                    ],
                    selected: {view.range},
                    onSelectionChanged: (ranges) =>
                        onChange((range: ranges.single, channelId: null)),
                  )
                else
                  Align(
                    alignment: AlignmentDirectional.centerStart,
                    child: TextButton(
                      onPressed: () =>
                          onChange((range: view.range, channelId: null)),
                      child: const Text('Back to Top Channels'),
                    ),
                  ),
                const SizedBox(height: Grid.md),
                ...activity.when(
                  loading: () => const [
                    Center(child: CircularProgressIndicator()),
                  ],
                  error: (_, _) => [
                    const Text('Couldn’t load channel activity.'),
                    TextButton(
                      onPressed: () =>
                          ref.invalidate(homeActivityProvider(view.range)),
                      child: const Text('Retry'),
                    ),
                  ],
                  data: (data) => [
                    if (data.capped)
                      const Text(
                        'Based on the latest available messages. Rankings are partial.',
                      ),
                    if (selected != null)
                      _ChannelThreads(channel: selected)
                    else if (data.channels.isEmpty)
                      const Text('No team channel activity in this period.')
                    else
                      for (final row in data.channels)
                        ListTile(
                          contentPadding: EdgeInsets.zero,
                          title: Text(row.channel.name),
                          trailing: Text(
                            '${row.messages.length} ${row.messages.length == 1 ? 'message' : 'messages'}',
                          ),
                          subtitle: ExcludeSemantics(
                            child: LinearProgressIndicator(
                              value:
                                  row.messages.length /
                                  data.channels.first.messages.length,
                              minHeight: Grid.xxs,
                            ),
                          ),
                          onTap: () => onChange((
                            range: view.range,
                            channelId: row.channel.id,
                          )),
                        ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ChannelThreads extends StatelessWidget {
  const _ChannelThreads({required this.channel});
  final RankedChannel channel;

  @override
  Widget build(BuildContext context) {
    final byId = {for (final event in channel.messages) event.id: event};
    final replies = <String, List<NostrEvent>>{};
    for (final message in channel.messages) {
      final thread = message.threadReference;
      if (thread.parentId != null) {
        replies
            .putIfAbsent(thread.rootId ?? thread.parentId!, () => [])
            .add(message);
      }
    }
    final threads = replies.entries.toList()
      ..sort((a, b) => b.value.length.compareTo(a.value.length));
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '${channel.messages.length} messages',
          style: context.textTheme.titleMedium,
        ),
        const SizedBox(height: Grid.md),
        if (threads.isEmpty)
          const Text('No thread replies in this period.')
        else ...[
          Text('Busiest threads', style: context.textTheme.titleSmall),
          for (final thread in threads.take(3))
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: Text(
                messagePreviewSource(
                  (byId[thread.key] ?? thread.value.first).content,
                  maxLines: 2,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
              trailing: Text(
                '${thread.value.length} ${thread.value.length == 1 ? 'reply' : 'replies'}',
              ),
            ),
        ],
      ],
    );
  }
}
