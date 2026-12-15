import 'dart:async';

import 'package:buzz/features/channels/channel.dart';
import 'package:buzz/features/channels/channel_actions_sheet.dart';
import 'package:buzz/features/channels/channel_management_provider.dart';
import 'package:buzz/features/channels/channel_sections/channel_sections_provider.dart';
import 'package:buzz/features/channels/channel_sections/channel_sections_storage.dart';
import 'package:buzz/shared/mentions/agent_identity_provider.dart';
import 'package:buzz/shared/relay/relay.dart';
import 'package:buzz/shared/theme/theme.dart';
import 'package:buzz/shared/widgets/buzz_toast_host.dart';
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _currentPubkey = 'me';

Channel _channel({
  String type = 'stream',
  bool isArchived = false,
  bool isMember = true,
}) => Channel(
  id: 'channel-id',
  name: type == 'dm' ? 'Alice' : 'general',
  channelType: type,
  visibility: 'open',
  description: '',
  createdBy: 'owner',
  createdAt: DateTime(2025),
  memberCount: 2,
  isMember: isMember,
  archivedAt: isArchived ? DateTime(2025, 1, 2) : null,
);

void main() {
  for (final native in [false, true]) {
    testWidgets(
      'archive closes the sheet at once, with Undo and a failure toast '
      '(native: $native)',
      (tester) async {
        var archive = Completer<void>();
        var unarchived = 0;
        Completer<String?>? selection;
        bool? result;
        const bridge = MethodChannel('buzz/channel_actions_sheet');
        if (native) {
          debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = const Size(951, 669);
          tester.view.padding = const FakeViewPadding(right: 76);
          tester.view.viewPadding = tester.view.padding;
          addTearDown(tester.view.reset);
          addTearDown(() => debugDefaultTargetPlatformOverride = null);
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            bridge,
            (call) async {
              if (call.method != 'present') return null;
              selection = Completer<String?>();
              return selection!.future;
            },
          );
          addTearDown(
            () => tester.binding.defaultBinaryMessenger
                .setMockMethodCallHandler(bridge, null),
          );
        }
        await tester.pumpWidget(
          ProviderScope(
            overrides: [
              currentPubkeyProvider.overrideWith((ref) => _currentPubkey),
              channelMembersProvider('channel-id').overrideWith(
                (ref) async => [
                  ChannelMember(
                    pubkey: _currentPubkey,
                    role: 'owner',
                    joinedAt: DateTime(2025),
                  ),
                ],
              ),
              channelSectionsProvider.overrideWith(
                () => _FakeChannelSectionsNotifier(const ChannelSectionStore()),
              ),
              agentOwnersProvider.overrideWithValue(
                const AsyncValue.data(<String, String>{}),
              ),
              channelActionsProvider.overrideWith(
                (ref) => _FakeChannelActions(
                  ref,
                  onArchiveChannel: () => archive.future,
                  onUnarchiveChannel: () async => unarchived++,
                ),
              ),
            ],
            child: MaterialApp(
              theme: AppTheme.light(),
              builder: (context, child) => BuzzToastHost(child: child!),
              home: Builder(
                builder: (context) => Scaffold(
                  body: TextButton(
                    onPressed: () async {
                      result = await showChannelDetailsSheet(
                        context: context,
                        channel: _channel(),
                        currentPubkey: _currentPubkey,
                        onMemberTap: (_, _) {},
                        personalChat: true,
                      );
                    },
                    child: const Text('Open settings'),
                  ),
                ),
              ),
            ),
          ),
        );

        Future<void> archiveFromSheet() async {
          await tester.tap(find.text('Open settings'));
          await tester.pumpAndSettle();
          if (native) {
            selection!.complete('Archive conversation');
          } else {
            await tester.scrollUntilVisible(
              find.text('Archive conversation').hitTestable(),
              200,
              scrollable: find.byType(Scrollable).last,
            );
            await tester.tap(find.text('Archive conversation'));
          }
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
        }

        // Archive asks nothing and closes the sheet before the relay answers.
        await archiveFromSheet();
        expect(find.text('Archive conversation'), findsNothing);
        expect(find.text('Open settings'), findsOneWidget);
        expect(result, isTrue);
        // On iOS the toast draws above a native layer that tests don't create.
        if (!native) {
          expect(find.text('Conversation archived'), findsOneWidget);
          await tester.tap(find.text('Undo'));
          await tester.pump();
          expect(unarchived, 1, reason: 'Undo unarchives');
        }
        archive.complete();
        await tester.pump(const Duration(seconds: 7));

        // A rejected archive says so once the relay answers.
        archive = Completer<void>();
        result = null;
        await archiveFromSheet();
        expect(result, isTrue);
        archive.completeError(Exception('rejected'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 500));
        if (!native) {
          expect(
            find.text('Couldn\u2019t archive conversation. Try again.'),
            findsOneWidget,
          );
        }
        await tester.pump(const Duration(seconds: 7));
        debugDefaultTargetPlatformOverride = null;
      },
    );
  }
}

class _FakeChannelSectionsNotifier extends ChannelSectionsNotifier {
  _FakeChannelSectionsNotifier(this._store);

  final ChannelSectionStore _store;

  @override
  ChannelSectionsState build() =>
      ChannelSectionsState(isReady: true, store: _store, version: 1);
}

class _FakeChannelActions extends ChannelActions {
  final Future<void> Function()? onArchiveChannel;
  final Future<void> Function()? onUnarchiveChannel;

  _FakeChannelActions(Ref ref, {this.onArchiveChannel, this.onUnarchiveChannel})
    : super(
        ref: ref,
        session: ref.read(relaySessionProvider.notifier),
        signedEventRelay: SignedEventRelay(
          session: ref.read(relaySessionProvider.notifier),
          nsec: null,
        ),
        currentPubkey: _currentPubkey,
      );

  @override
  Future<void> archiveChannel(String channelId) async {
    await onArchiveChannel?.call();
  }

  @override
  Future<void> unarchiveChannel(String channelId) async {
    await onUnarchiveChannel?.call();
  }
}
