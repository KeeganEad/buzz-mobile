import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_actions_sheet.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  for (final sheet in [false, true]) {
    testWidgets(
      'dark Channel Details ${sheet ? "sheet" : "page"} raises member groups',
      (tester) async {
        SharedPreferences.setMockInitialValues({});
        final channel = Channel(
          id: 'channel-id',
          name: 'general',
          channelType: 'stream',
          visibility: 'open',
          description: '',
          createdBy: 'owner',
          createdAt: DateTime(2025),
          memberCount: 2,
          isMember: true,
        );
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              channelMembersProvider(
                channel.id,
              ).overrideWith((ref) async => []),
              agentOwnersProvider.overrideWithValue(
                const AsyncValue.data(<String, String>{}),
              ),
            ],
            child: MaterialApp(
              theme: AppTheme.dark(),
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () {
                      if (sheet) {
                        showChannelDetailsSheet(
                          context: context,
                          channel: channel,
                          currentPubkey: 'me',
                        );
                      } else {
                        showChannelDetailsPage(
                          context: context,
                          channel: channel,
                          currentPubkey: 'me',
                          onMemberTap: (_, _) {},
                        );
                      }
                    },
                    child: const Text('Details'),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Details'));
        await tester.pumpAndSettle();
        final members = find.byKey(
          const ValueKey('channel-details-members-card'),
        );
        final theme = Theme.of(tester.element(members));
        expect(theme.scaffoldBackgroundColor, darkColorScheme.surfaceContainer);
        // Android paints the first row inside a transparent card.
        final card = find
            .descendant(of: members, matching: find.byType(Material))
            .at(theme.platform == TargetPlatform.android ? 1 : 0);
        expect(
          tester.widget<Material>(card).color,
          darkColorScheme.surfaceContainerHigh,
        );
      },
      variant: TargetPlatformVariant({
        TargetPlatform.android,
        // iOS presents the sheet through a native host.
        if (!sheet) TargetPlatform.iOS,
      }),
    );
  }
}
