// The notifier's own ref and state, used from its library-private extension.
// ignore_for_file: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
part of 'channels_provider.dart';

/// Quiet messages in unread state: `audience: agents` messages, and agents'
/// messages in conversations an extension named quiet for agents (see
/// [QuietAgentMessages]). Neither is recorded as unread, so neither earns
/// attention, reaches Activity or the Home recap, or moves its conversation
/// up the list.
extension _ChannelQuietAgents on ChannelsNotifier {
  /// The classifier now. A loop over many events reads it once and passes it
  /// on, rather than opening a subscription per event.
  QuietAgentMessages get _quietAgents => ref.read(quietAgentMessagesProvider);

  /// Whether [event], read in [channel] (null when not known), is quiet. A
  /// loop over many events passes the classifier it read once as [quiet].
  bool _isQuiet(
    NostrEvent event,
    Channel? channel, [
    QuietAgentMessages? quiet,
  ]) => (quiet ?? _quietAgents).isQuiet(
    event,
    channelType: channel?.channelType,
    channelId: channel?.id,
  );

  /// Asks for the profiles that would say whether [event], in a named
  /// conversation, is an agent's (its sender's, and a relayed agent's), so a
  /// later [_requiet] can tell. Its messages count meanwhile, as a person's.
  void _loadUnknownSender(
    NostrEvent event,
    Channel channel, [
    QuietAgentMessages? quiet,
  ]) {
    final senders = (quiet ?? _quietAgents).unknownSenders(
      event,
      channelType: channel.channelType,
      channelId: channel.id,
    );
    if (senders.isNotEmpty) _requestProfiles(senders);
  }

  void _deferSender(
    NostrEvent event,
    String id,
    String? type,
    QuietAgentMessages quiet,
  ) {
    if (quiet
        .unknownSenders(
          event,
          channelId: id,
          channelType: type,
          markRequested: false,
        )
        .isNotEmpty) {
      _deferredSenders.putIfAbsent(id, () => {})[event.id] = type;
    }
  }

  void _requestDeferredSenders() {
    if (!ref.mounted ||
        !ref.read(appForegroundProvider) ||
        _deferredSenders.isEmpty) {
      return;
    }
    final quiet = _quietAgents;
    final senders = <String>{};
    for (final MapEntry(key: channel, value: pending)
        in _deferredSenders.entries) {
      final held = _observedUnreadEventsByChannel[channel];
      for (final MapEntry(key: id, value: type) in pending.entries) {
        final event = held?[id]?.recapEvent;
        if (event == null) continue;
        senders.addAll(
          quiet.unknownSenders(event, channelId: channel, channelType: type),
        );
      }
    }
    _deferredSenders.clear();
    if (senders.isNotEmpty) requestSenderProfiles(ref, senders.toList());
  }

  /// Asks the user cache for [senders]' profiles after the current build.
  void _requestProfiles(List<String> senders) {
    scheduleMicrotask(() {
      if (ref.mounted) {
        requestSenderProfiles(ref, senders);
      }
    });
  }

  void _listenQuietAgentMessages() =>
      ref.listen(quietAgentMessagesProvider, (_, next) => _requiet(next));

  /// Drops held unread events that are quiet now: a conversation was named
  /// after they arrived, or their sender turned out to be an agent. Only
  /// named channels are checked. The list position they already earned
  /// stays. A held event whose sender isn't known yet asks for its profile,
  /// as on arrival, so a conversation named after its messages arrived
  /// resolves them too. Each sender is asked for once per community and
  /// identity ([QuietAgentMessages.unknownSenders]).
  void _requiet(QuietAgentMessages quiet) {
    final foreground = ref.read(appForegroundProvider);
    final removed = <String>{};
    final unknown = <String>{};
    final channels = {
      for (final channel in state.asData?.value ?? const <Channel>[])
        channel.id: channel,
    };
    for (final MapEntry(key: channelId, value: events)
        in _observedUnreadEventsByChannel.entries.toList()) {
      if (!quiet.names(channelId)) continue;
      final channelType = channels[channelId]?.channelType;
      final before = events.length;
      NostrEvent? oldestRemoved;
      events.removeWhere((id, observed) {
        // A backlog marker carries no event: it stands in for older unread
        // messages, not for its own.
        final event = observed.recapEvent;
        if (event == null) return false;
        if (!quiet.isQuiet(
          event,
          channelType: channelType,
          channelId: channelId,
        )) {
          // A classification change can arrive while a grant is suspended.
          // Keep the resume pass responsible for those profile requests.
          if (!foreground) {
            _deferSender(event, channelId, channelType, quiet);
            return false;
          }
          unknown.addAll(
            quiet.unknownSenders(
              event,
              channelType: channelType,
              channelId: channelId,
            ),
          );
          return false;
        }
        _deferredSenders[channelId]?.remove(id);
        removed.add(id);
        if (oldestRemoved == null ||
            event.createdAt < oldestRemoved!.createdAt) {
          oldestRemoved = event;
        }
        return true;
      });
      if (events.length == before) continue;
      // A window full of messages that turned quiet can hide an older unread
      // one, as after a deletion, so the next catch-up reads it whole.
      _unreadCaughtUpByChannel.remove(channelId);
      _observedUnreadRevisions.touch(channelId);
      if (events.isEmpty) {
        _observedUnreadEventsByChannel.remove(channelId);
        _latestObservedByChannel.remove(channelId);
        // Until then, a full window that turned quiet counts its oldest
        // message as a backlog marker, as catch-up does, so the channel
        // stays unread rather than reading as caught up. The window may have
        // filled with messages that were quiet already, or that earlier
        // rechecks dropped, so catch-up's finding counts too.
        final channel = channels[channelId];
        final full =
            before >= _unreadCatchUpLimit ||
            _fullUnreadWindows.contains(channelId);
        if (full && channel != null) {
          _recordUnreadEvent(
            channel,
            oldestRemoved!,
            ref.read(myPubkeyProvider) ?? '',
            countQuiet: true,
          );
          final marked = _observedUnreadEventsByChannel[channelId];
          if (marked != null && marked.isNotEmpty) {
            _latestObservedByChannel[channelId] = oldestRemoved!.createdAt;
          }
        }
      } else {
        _latestObservedByChannel[channelId] = events.values
            .map((event) => event.createdAt)
            .reduce(max);
      }
    }
    if (unknown.isNotEmpty) _requestProfiles(unknown.toList());
    if (removed.isEmpty) return;
    pruneHomeFeedTargets(_lifecycleRef, removed);
    state = state.whenData((channels) => List<Channel>.of(channels));
  }
}
