import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:uuid/uuid.dart';

import '../../../shared/me/me_sync.dart';
import '../../../shared/relay/relay_provider.dart';
import '../../../shared/relay/relay_session_types.dart';
import '../channel.dart';
import '../channel_management_provider.dart';
import '../channels_provider.dart';
import '../me/me_page.dart' show startSoloChatFromForward;
import '../send_message_provider.dart';
import '../text_outbox_provider.dart';
import 'forward_models.dart';
import 'forward_prefill.dart';

/// Sends forwards through the app's own relay session.
///
/// A forward to a conversation or to people joins the app's message outbox,
/// as a message typed in that conversation would, so the sheet closes once
/// it is saved: the outbox delivers it, retries it, and shows it in that
/// conversation if it can't be sent. A new Solo chat is made with the
/// forward as its first message, which the chat keeps until it exists.
///
/// One sender serves one Forward sheet. It remembers the DM it opened and
/// the Solo chat it began for a target, so a second try after a failure
/// finishes the first rather than making another. It refuses to send once
/// the app has left the community the message was long-pressed in
/// ([stillCurrent]), so a forward never lands in another community.
class AppForwardSender implements ForwardSender {
  AppForwardSender(this._ref, {required bool Function() stillCurrent})
    : _stillCurrent = stillCurrent,
      _container = ProviderScope.containerOf(_ref.context, listen: false);

  /// The sheet's ref, which a new Solo chat is made through.
  final WidgetRef _ref;
  final bool Function() _stillCurrent;
  final ProviderContainer _container;

  final Map<String, Channel> _opened = {};
  final Map<String, String> _soloIds = {};

  @override
  Future<ForwardDelivery> send(ForwardRequest request) async {
    if (!_stillCurrent()) {
      throw ActiveCommunityChangedError(
        'The community changed, so this wasn’t forwarded.',
      );
    }
    // Read once, before anything is opened or created: the enqueue refuses
    // if the community changes while the destination is resolved.
    final scope = _container.read(textOutboxScopeProvider);
    final target = request.target;
    final tags = request.event.tags;
    if (target is ForwardNewSoloTarget) {
      final id = _soloIds.putIfAbsent(target.key, () => const Uuid().v4());
      final channel = await startSoloChatFromForward(
        _ref,
        channelId: id,
        assistant: target.agent.pubkey,
        title: request.note,
        content: request.event.content,
        tags: tags,
      );
      return ForwardDelivery(channelId: channel.id, label: channel.name);
    }

    final channel = await _destination(target);
    // As on desktop, a forward addresses only the people its note mentions;
    // a Solo chat's note starts with a mention of its agent instead.
    final recipients = request.mentionPubkeys;
    final personal = forwardIsPersonalChat(
      channel,
      _container.read(myPubkeyProvider),
      () => _container.read(meGroupsProvider).value?.channels ?? const [],
    );
    final content = request.event.content;
    if (_container.read(textOutboxSupportedProvider)) {
      await _container.read(queueConversationTextProvider)(
        scope: scope,
        id: const Uuid().v4(),
        channelId: channel.id,
        channel: channel,
        text: content,
        content: content,
        recipients: recipients,
        tags: tags,
        personal: personal,
      );
    } else {
      // Without an outbox, as the composer does there, it sends directly.
      await _container
          .read(sendMessageProvider)
          .call(
            channelId: channel.id,
            content: content,
            mentionPubkeys: recipients,
            channel: channel,
            mediaTags: tags,
          );
    }
    return ForwardDelivery(channelId: channel.id, label: target.label);
  }

  Future<Channel> _destination(ForwardTarget target) async {
    final cached = _opened[target.key];
    if (cached != null) return cached;
    final Channel channel;
    switch (target) {
      case ForwardConversationTarget(:final conversation):
        final found = _container.read(channelByIdProvider(conversation.id));
        if (found == null) {
          throw StateError('This conversation is no longer available.');
        }
        channel = found;
      case ForwardPeopleTarget(:final people):
        channel = await _container
            .read(channelActionsProvider)
            .openDm(
              pubkeys: [for (final p in people) p.pubkey],
              // Never with history: that joins named agents to a DM these
              // people already share, which the forward doesn't disclose.
              waitForChannelList: false,
            );
      case ForwardNewSoloTarget():
        throw StateError('A new Solo chat is created with its first message.');
    }
    _opened[target.key] = channel;
    return channel;
  }
}
