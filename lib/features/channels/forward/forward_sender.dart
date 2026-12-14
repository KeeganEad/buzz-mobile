import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../shared/relay/relay.dart';
import '../channel.dart';
import '../channel_management_provider.dart';
import '../channels_provider.dart';
import '../dm_channel_labels.dart';
import '../me/me_page.dart' show startSoloChatFromForward;
import '../queued_event_journal.dart';
import '../send_message_provider.dart';
import '../../../shared/identity_names/identity_names_provider.dart';
import 'forward_models.dart';

/// Sends forwards through the app's own relay session.
///
/// One sender serves one Forward sheet. It remembers what it already made for
/// a target (the DM it opened, the Solo chat it began, the event it signed)
/// so a second try after a failure finishes the first rather than repeating
/// it: the same signed event is published again, and the relay treats a copy
/// it already has as delivered.
class AppForwardSender implements ForwardSender {
  AppForwardSender(this._ref);

  final WidgetRef _ref;

  final Map<String, Channel> _opened = {};
  final Map<String, NostrEvent> _signed = {};
  final Map<String, String> _soloIds = {};

  @override
  Future<ForwardDelivery> send(ForwardRequest request) async {
    final target = request.target;
    final tags = request.event.tags;
    if (target is ForwardNewSoloTarget) {
      final id = _soloIds.putIfAbsent(target.key, () => const Uuid().v4());
      final channel = await startSoloChatFromForward(
        _ref,
        channelId: id,
        assistant: target.agent.pubkey,
        content: request.event.content,
        tags: tags,
      );
      return ForwardDelivery(channelId: channel.id, label: channel.name);
    }

    final channel = await _destination(target);
    final recipients = await _recipients(channel, request.mentionPubkeys);
    final sender = _ref.read(outboxSendMessageProvider);
    // Sign once. A try after a failure republishes that event, so a relay
    // that took the first one never sees a second copy.
    final saved = _signed[target.key];
    final journal = QueuedEventJournal(saved, (event) async {
      _signed[target.key] = event;
    });
    await journal.run(
      () => sender.call(
        channelId: channel.id,
        content: request.event.content,
        mentionPubkeys: recipients,
        channel: channel,
        mediaTags: tags,
      ),
    );
    final event = _signed[target.key];
    if (event != null) {
      _ref.read(showOutboxAcceptedProvider)(
        channelId: channel.id,
        personal: channel.isSolo,
        event: event,
      );
    }
    return ForwardDelivery(channelId: channel.id, label: _label(channel));
  }

  Future<Channel> _destination(ForwardTarget target) async {
    final cached = _opened[target.key];
    if (cached != null) return cached;
    final Channel channel;
    switch (target) {
      case ForwardConversationTarget(:final conversation):
        final found = _ref.read(channelByIdProvider(conversation.id));
        if (found == null) {
          throw StateError('This conversation is no longer available.');
        }
        channel = found;
      case ForwardPeopleTarget(:final people):
        channel = await _ref
            .read(channelActionsProvider)
            .openDm(
              pubkeys: [for (final p in people) p.pubkey],
              waitForChannelList: false,
              includeHistory: true,
            );
      case ForwardNewSoloTarget():
        throw StateError('A new Solo chat is created with its first message.');
    }
    _opened[target.key] = channel;
    return channel;
  }

  /// The people the message addresses. A forward to a Solo chat with no
  /// mention goes to the chat's agents, so one answers it as it would a
  /// message typed there.
  Future<List<String>> _recipients(
    Channel channel,
    List<String> mentions,
  ) async {
    if (mentions.isNotEmpty || !channel.isSolo) return mentions;
    final members = await _ref.read(channelMembersProvider(channel.id).future);
    return [
      for (final member in members)
        if (member.isBot) member.pubkey,
    ];
  }

  String _label(Channel channel) => resolveDmChannelDisplayLabel(
    channel,
    names: _ref.read(identityNameSourcesProvider),
    currentPubkey: _ref.read(myPubkeyProvider),
  );
}
