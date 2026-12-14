import 'dart:collection';

import 'package:flutter/foundation.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

import 'channel.dart';
import 'channels_provider.dart';
import 'message_content/channel_token_pattern.dart';

/// Lowercased channel name to channel id, for `#channel` links.
///
/// `channelsProvider` publishes a new list on every live event, so watching it
/// rebuilds every message row. This notifies only when a name or id changes.
final channelIdsByNameProvider =
    NotifierProvider<ChannelIdsByName, Map<String, String>>(
      ChannelIdsByName.new,
    );

class ChannelIdsByName extends Notifier<Map<String, String>> {
  @override
  Map<String, String> build() {
    ref.listen(channelsProvider, (_, next) {
      final updated = _buildMap(next.value);
      if (!mapEquals(state, updated)) {
        state = updated;
      }
    });
    return _buildMap(ref.read(channelsProvider).value);
  }

  ChannelNameSnapshot _buildMap(List<Channel>? channels) =>
      ChannelNameSnapshot._({
        for (final channel in channels ?? const <Channel>[])
          channel.name.toLowerCase(): channel.id,
      });

  @override
  bool updateShouldNotify(
    Map<String, String> previous,
    Map<String, String> next,
  ) => !mapEquals(previous, next);
}

/// The immutable name index published for a community. Its Markdown metadata
/// is shared by every row that consumes this snapshot.
final class ChannelNameSnapshot extends UnmodifiableMapView<String, String> {
  ChannelNameSnapshot(Map<String, String> names) : super(Map.of(names));

  ChannelNameSnapshot._(super.map);

  late final RegExp tokenPattern = channelTokenPattern(keys);
}
