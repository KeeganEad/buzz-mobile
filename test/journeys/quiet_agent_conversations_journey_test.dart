import 'package:buzz_extension_api/buzz_extension_api.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:nostr/nostr.dart' as nostr;

import 'app_journey.dart';
import 'quiet_agent_journey_support.dart';

const _general = '11111111-1111-4111-8111-111111111111';
const _launch = '22222222-2222-4222-8222-222222222222';
const _dm = '33333333-3333-4333-8333-333333333333';

void main() {
  testWidgets('agents are quiet in a channel an extension names: no badge, '
      'no Activity, no recap, but their messages still show', (tester) async {
    final scout = nostr.Keys.generate();
    final extension = QuietTestExtension();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general', _launch: 'launch'},
      overrides: quietAgentOverrides(extension),
      beforeLaunch: (app) => app.relay.seed([agentDirectoryEntry(app, scout)]),
    );
    final posts = AgentPosts(app);
    extension.name([const QuietAgentConversation.channel(_general)]);
    await app.settle();

    posts.by(scout, _general, 'build finished');
    posts.by(scout, _general, 'can you check the logs?', mentionsMe: true);
    await app.settle();
    expect(app.sees('You’re all caught up.'), isTrue, reason: 'no recap');
    expect(app.sees('Activity, unread items'), isFalse);
    await app.openTab('Messages');
    expect(app.badges, isEmpty);

    // The same agent outside the named channel counts as before.
    posts.by(scout, _launch, 'launch build finished');
    await app.settle();
    expect(app.badges, {'launch': 'Unread'});

    // A person in the named channel counts as before.
    app.teammatePosts(_general, 'lunch?');
    await app.settle();
    expect(app.badges, {'general': 'Unread', 'launch': 'Unread'});

    await app.tapText('general');
    app.expectSees(['build finished', 'can you check the logs?', 'lunch?']);
    await app.back();
    expect(app.badges, {'launch': 'Unread'});
    await app.quit();
  });

  testWidgets('in a named thread, an agent and a person relaying for their '
      'own agent are quiet; the rest of the channel is not', (tester) async {
    final scout = nostr.Keys.generate();
    final tess = nostr.Keys.generate();
    final helper = nostr.Keys.generate();
    final extension = QuietTestExtension();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: quietAgentOverrides(extension),
      // Helper isn't in the directory, and nothing loads its profile until
      // a message relayed from it arrives in the named thread.
      beforeLaunch: (app) => app.relay.seed([
        agentDirectoryEntry(app, scout),
        agentProfile(app, helper, 'Helper', owner: tess),
      ]),
    );
    final posts = AgentPosts(app);
    await app.openTab('Messages');
    final root = app.teammatePosts(_general, 'tracking the release here');
    await app.settle();
    await app.tapText('general');
    await app.back();
    expect(app.badges, isEmpty);

    extension.name([QuietAgentConversation.thread(_general, root.id)]);
    await app.settle();

    posts.by(scout, _general, 'step 1 done', replyTo: root, mentionsMe: true);
    posts.by(
      tess,
      _general,
      'step 2 done',
      replyTo: root,
      mentionsMe: true,
      relayedFrom: helper.public,
    );
    await app.settle();
    expect(app.badges, isEmpty);

    // The agent's mention outside the thread needs attention, as does Tess
    // writing as herself in the thread.
    posts.by(scout, _general, 'outside the thread', mentionsMe: true);
    await app.settle();
    expect(app.badges, {'general': 'Needs your attention'});
    await app.tapText('general');
    await app.back();
    expect(app.badges, isEmpty);

    posts.by(tess, _general, 'from me', replyTo: root, mentionsMe: true);
    await app.settle();
    expect(app.badges, {'general': 'Needs your attention'});
    await app.quit();
  });

  testWidgets('a sender not yet known as an agent counts until its profile '
      'shows it is one, and quiet outlasts the scope', (tester) async {
    final owner = nostr.Keys.generate();
    final newcomer = nostr.Keys.generate();
    final extension = QuietTestExtension();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: quietAgentOverrides(extension),
      beforeLaunch: (app) => app.relay.seed([
        agentProfile(app, newcomer, 'Newcomer', owner: owner),
      ]),
    );
    final posts = AgentPosts(app);
    await app.openTab('Messages');
    extension.name([const QuietAgentConversation.channel(_general)]);
    await app.settle();

    // Not in the directory and its profile not loaded yet: a person, until
    // the profile the app then loads carries a verified owner.
    final slowProfiles = app.relay.holdReq();
    posts.by(newcomer, _general, 'hello from a new agent');
    await app.settle();
    expect(app.badges, {'general': 'Unread'});
    slowProfiles.complete();
    await app.settle();
    expect(app.badges, isEmpty, reason: 'its profile shows it is an agent');

    // Quiet stays after the extension stops naming the channel, across a
    // reconnect, while new agent messages count again.
    extension.name(const []);
    app.relay.drop();
    await app.settle(const Duration(seconds: 10));
    expect(app.relay.sockets.length, greaterThan(1), reason: 'reconnected');
    expect(app.badges, isEmpty);
    posts.by(newcomer, _general, 'and now I count');
    await app.settle();
    expect(app.badges, {'general': 'Unread'});
    await app.quit();
  });

  testWidgets('naming a conversation after an unknown sender\'s messages '
      'arrived loads its profile and quiets them', (tester) async {
    final owner = nostr.Keys.generate();
    final newcomer = nostr.Keys.generate();
    final extension = QuietTestExtension();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: quietAgentOverrides(extension),
      beforeLaunch: (app) => app.relay.seed([
        agentProfile(app, newcomer, 'Newcomer', owner: owner),
      ]),
    );
    final posts = AgentPosts(app);
    await app.openTab('Messages');
    posts.by(newcomer, _general, 'hello from a new agent');
    await app.settle();
    expect(app.badges, {'general': 'Unread'});

    extension.name([const QuietAgentConversation.channel(_general)]);
    await app.settle();
    expect(app.badges, isEmpty, reason: 'its profile shows it is an agent');
    await app.quit();
  });

  testWidgets('an agent\'s direct message always counts, even when an '
      'extension names its channel', (tester) async {
    final scout = nostr.Keys.generate();
    final extension = QuietTestExtension();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: quietAgentOverrides(extension),
      beforeLaunch: (app) => app.relay.seed([
        agentDirectoryEntry(app, scout),
        app.relay.sign(
          kind: 39002,
          tags: [
            ['d', _dm],
            ['p', app.relay.pubkey],
            ['p', scout.public],
          ],
        ),
        app.relay.sign(
          kind: 39000,
          tags: [
            ['d', _dm],
            ['name', 'scout'],
            ['t', 'dm'],
            ['private'],
            ['p', app.relay.pubkey],
            ['p', scout.public],
          ],
        ),
      ]),
    );
    final posts = AgentPosts(app);
    await app.openTab('Messages');
    extension.name(const [
      QuietAgentConversation.channel(_general),
      QuietAgentConversation.channel(_dm),
    ]);
    await app.settle();
    expect(app.badges, isEmpty);

    posts.by(scout, _general, 'build finished');
    posts.by(scout, _dm, 'your build finished');
    await app.settle();
    expect(app.badges.keys, isNot(contains('general')));
    expect(app.badges.values, ['Needs your attention'], reason: 'the DM');
    await app.quit();
  });

  testWidgets('conversations named for another identity name nothing', (
    tester,
  ) async {
    final scout = nostr.Keys.generate();
    final extension = QuietTestExtension();
    final app = await AppJourney.start(
      tester,
      channels: {_general: 'general'},
      overrides: quietAgentOverrides(extension),
      beforeLaunch: (app) => app.relay.seed([agentDirectoryEntry(app, scout)]),
    );
    final posts = AgentPosts(app);
    await app.openTab('Messages');
    final mine = extension.host!.identity!;
    extension.scopes.value = QuietAgentConversations(
      identity: ExtensionIdentity(
        pubkey: nostr.Keys.generate().public,
        relayUrl: mine.relayUrl,
      ),
      conversations: const [QuietAgentConversation.channel(_general)],
    );
    await app.settle();

    posts.by(scout, _general, 'build finished');
    await app.settle();
    expect(app.badges, {'general': 'Unread'});
    await app.quit();
  });
}
