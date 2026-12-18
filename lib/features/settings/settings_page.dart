import '../../shared/widgets/buzz_switch.dart';
import '../../shared/extensions/extension_registry.dart';
import '../../shared/extensions/extension_visibility.dart';
import '../../shared/settings/name_preference.dart';
import '../../shared/verified_profiles/verified_profile_directory.dart';
import '../../shared/settings/follow_up_behavior.dart';
import '../../shared/widgets/buzz_setting_menu.dart';
import 'package:buzz/shared/widgets/feedback_snackbar.dart';
import 'package:buzz/shared/widgets/buzz_toast.dart';
import 'package:buzz/shared/widgets/adaptive_conversation_pane.dart';

import 'dart:async';

import 'package:buzz/shared/crypto/event_signing.dart';
import 'package:flutter/foundation.dart';
import 'package:duo_kit/duo_kit.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_hooks/flutter_hooks.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';
import 'package:buzz/shared/theme/buzz_icons.dart';
import 'package:nostr/nostr.dart' as nostr;
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../shared/auth/auth.dart';
import '../../shared/identity_transfer/nsec_export_sheet.dart';
import '../../shared/clipboard_utils.dart';
import '../../shared/diagnostics/diagnostic_reporter.dart';
import '../../shared/widgets/confirmation_dialog.dart';
import '../../shared/hosted/hosted_environment.dart';
import '../../shared/hosted/organization_environment.dart';
import 'theme_picker_page.dart';
import '../../shared/hosted/sign_out.dart';
import '../../shared/push/push_bridge.dart';
import '../../shared/push/push_relay_capability_provider.dart';
import '../../shared/push/push_bootstrap.dart';
import '../../shared/relay/relay.dart';
import '../../shared/utils/string_utils.dart';
import '../pairing/pairing_provider.dart';
import '../../shared/theme/theme.dart';
import '../../shared/widgets/app_list.dart';
import '../../shared/widgets/app_list_card.dart';
import '../../shared/widgets/frosted_app_bar.dart';
import '../../shared/widgets/frosted_scaffold.dart';
import '../../shared/widgets/duo_toolbar.dart';
import '../../shared/widgets/bottom_up_page_route.dart';
import '../../shared/widgets/ios_glass_navigation_button.dart';
import '../../shared/widgets/immediate_page_route.dart';

part 'settings_page/profile_section.dart';
part 'settings_page/status_section.dart';
part 'settings_page/connection_section.dart';
part 'settings_page/notifications_section.dart';
part 'settings_page/builderlab_account_section.dart';
part 'settings_page/diagnostics_section.dart';
part 'settings_page/extensions_section.dart';

Widget _emptyProfileEditPage(BuildContext context) => const SizedBox.shrink();

class SettingsPage extends HookConsumerWidget {
  /// Creates the settings page.
  const SettingsPage({
    super.key,
    required this.profileHeader,
    required this.identityRecoveryPageBuilder,
    this.profileEditPageBuilder = _emptyProfileEditPage,
    this.onSetStatus,
    this.onEditDisplayName,
    this.onEditProfileDescription,
  });

  /// Header widget displayed at the top of settings.
  final Widget profileHeader;

  /// Builds the identity-recovery page pushed from the recovery settings row.
  final WidgetBuilder identityRecoveryPageBuilder;

  /// Builds the current-user profile editor opened from the Photo row.
  final WidgetBuilder profileEditPageBuilder;

  /// Opens the current-user status editor.
  final void Function(BuildContext context)? onSetStatus;

  /// Opens the display-name editor from the settings section.
  final Future<void> Function(BuildContext context)? onEditDisplayName;

  /// Opens the profile-description editor from the settings section.
  final Future<void> Function(BuildContext context)? onEditProfileDescription;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final packageInfoFuture = useMemoized(() => PackageInfo.fromPlatform());
    final packageInfo = useFuture(packageInfoFuture);
    final strip = FoldGeometry.of(context).strip;
    final portrait = hasIosPortraitHeader(context);
    final avatarFirst =
        defaultTargetPlatform == TargetPlatform.iOS &&
        strip != null &&
        !portrait;
    // The profile header already supplies Grid.sm above the avatar.
    // On Duo reserve the native bar plus eight points in total.
    final topSectionHeight =
        frostedAppBarHeight(
          context,
          bottomHeight: Grid.xxs,
          useNativeNavigation: !portrait,
          alignWithStatusRegion: portrait,
        ) -
        (avatarFirst ? Grid.sm : 0);

    final wide = usesConversationPanes(context, strip: strip);

    // Keep the list and its pending sign-out dialog attached across folds.
    final listMessenger = useMemoized(
      () => GlobalKey<ScaffoldMessengerState>(),
    );
    // A save can fail between the tap to reopen Notifications and its first
    // frame. Keep the notice above both panes for its entire lifetime.
    void showNotificationError() {
      if (!context.mounted) return;
      showBuzzToast(
        context,
        'Couldn’t turn on notifications. Try again.',
        kind: ToastKind.error,
      );
    }

    final controller = useMemoized(ConversationPaneController.new);
    useEffect(() => controller.dispose, [controller]);
    useListenable(controller);
    final extensions = _extensionsVisible(ref);
    final diagnostics = ref.watch(diagnosticReporterProvider).reporting;
    final hasKey = ref.watch(relayConfigProvider).nsec?.isNotEmpty ?? false;
    final mainSections = <(String, IconData, Widget)>[
      (
        'Profile',
        BuzzIcons.userCircle,
        _ProfileSection(
          profileEditPageBuilder: profileEditPageBuilder,
          onEditDisplayName: onEditDisplayName,
          onEditProfileDescription: onEditProfileDescription,
        ),
      ),
      ('Appearance', BuzzIcons.sunMoon, const ThemePickerPage()),
      if (_useNotificationsVisible(
        ref,
        selected: controller.selectedId == 'Notifications',
      ))
        (
          'Notifications',
          BuzzIcons.bell,
          _NotificationsSection(onSaveFailed: showNotificationError),
        ),
      ('Chats', BuzzIcons.messageCircle, const _ChatSettings()),
      if (hasKey || HostedEnvironment.enabled)
        (
          'Identity',
          BuzzIcons.fingerprint,
          Column(
            children: [
              if (HostedEnvironment.enabled) const _BuilderlabAccountSection(),
              _ConnectionSection(
                identityRecoveryPageBuilder: identityRecoveryPageBuilder,
              ),
            ],
          ),
        ),
    ];
    final developerSections = <(String, IconData, Widget)>[
      if (extensions || diagnostics)
        (
          'Developer',
          BuzzIcons.code,
          Column(
            children: [
              if (extensions) const _ExtensionsSection(label: 'Extensions'),
              if (diagnostics) const _DiagnosticsSection(),
            ],
          ),
        ),
    ];
    final groups = [
      mainSections,
      if (developerSections.isNotEmpty) developerSections,
    ];
    final sections = groups.expand((group) => group);
    Widget detail(String name, Widget section) => Builder(
      builder: (detailContext) => FrostedScaffold(
        useUtilitySurfaceTheme: true,
        appBar: FrostedAppBar(
          nativeTitle: name,
          title: Text(name),
          automaticallyImplyLeading: !usesConversationPanes(
            detailContext,
            windowSize:
                View.of(detailContext).physicalSize /
                View.of(detailContext).devicePixelRatio,
          ),
        ),
        body: ListView(
          padding: EdgeInsets.only(
            top: frostedAppBarHeight(detailContext),
            bottom: MediaQuery.paddingOf(detailContext).bottom + Grid.xs,
          ),
          children: [section],
        ),
      ),
    );
    useEffect(
      () {
        final valid = sections.any(
          (section) => section.$1 == controller.selectedId,
        );
        if (!valid && !wide && controller.selectedId != null) {
          // Finish the compact route after the navigator's build, e.g. when
          // opting out removes Notifications on a device without a gateway.
          final selection = controller.selectionKey;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (context.mounted &&
                controller.selectionKey == selection &&
                controller.selectedId != null) {
              controller.detailNavigator?.maybePop();
            }
          });
        }
        if (!valid && wide) {
          final section = sections.first;
          controller.open(
            section.$1,
            (_) => detail(section.$1, section.$3),
            animate: false,
          );
        }
        return null;
      },
      [
        wide,
        controller.selectedId,
        sections.map((section) => section.$1).join(','),
      ],
    );

    // Keep feedback local even while Home is mounted during the transition.
    return Theme(
      data: utilitySurfaceThemeData(Theme.of(context)),
      child: ScaffoldMessenger(
        child: AdaptiveConversationDestination(
          preferredListWidth: avatarFirst ? 375 : null,
          emptyLabel: 'Select a setting',
          listToolbarSlots: 1,
          controller: controller,
          persistentSelection: sections.any(
            (section) => section.$1 == controller.selectedId,
          ),
          child: ScaffoldMessenger(
            key: listMessenger,
            child: FrostedScaffold(
              useUtilitySurfaceTheme: true,
              appBar: FrostedAppBar(
                useNativeNavigation: !portrait,
                alignWithStatusRegion: portrait,
                centerTitle: true,
                nativeTitle: '',
                railOnly: avatarFirst,
                nativeLeading: IosNavigationAction(
                  label: 'Close settings',
                  symbol: 'xmark',
                  onPressed: () => Navigator.of(context).pop(),
                ),
                automaticallyImplyLeading: false,
                horizontalInset: Grid.gutter,
                leading: Theme.of(context).platform == TargetPlatform.iOS
                    ? IosGlassNavigationButton(
                        key: const ValueKey('settings-ios-glass-close'),
                        icon: IosGlassNavigationIcon.close,
                        semanticLabel: 'Close settings',
                        onPressed: () {
                          unawaited(HapticFeedback.lightImpact());
                          Navigator.of(context).pop();
                        },
                        foregroundColor: navigationPrimaryForeground(context),
                      )
                    : SizedBox(
                        width: Grid.xl,
                        height: Grid.xl,
                        child: IconButton(
                          tooltip: 'Close settings',
                          onPressed: () {
                            unawaited(HapticFeedback.lightImpact());
                            Navigator.of(context).pop();
                          },
                          color: navigationPrimaryForeground(context),
                          icon: const Icon(BuzzIcons.x),
                        ),
                      ),
                bottomHeight: Grid.xxs,
                bottom: const SizedBox.expand(),
              ),
              body: ListView(
                padding: EdgeInsets.only(
                  top: topSectionHeight,
                  bottom: MediaQuery.paddingOf(context).bottom + Grid.xs,
                ),
                children: [
                  profileHeader,
                  _StatusSection(onSetStatus: onSetStatus),
                  for (final group in groups)
                    AppListCard(
                      verticalPadding: Grid.twelve,
                      children: [
                        for (final (name, icon, page) in group)
                          AppListRow(
                            icon: icon,
                            title: name,
                            trailing: const _RowChevron(),
                            onTap: () {
                              controller.open(
                                name,
                                (_) => page is ThemePickerPage
                                    ? page
                                    : detail(name, page),
                                animate: !wide,
                              );
                            },
                          ),
                      ],
                    ),
                  // Rarely needed, so it sits last.
                  AppListCard(
                    verticalPadding: Grid.twelve,
                    children: [
                      // Below Settings' own messenger, so a failure shows
                      // here rather than on the page underneath.
                      Builder(
                        builder: (rowContext) => AppListRow(
                          key: const Key('settings-sign-out'),
                          icon: BuzzIcons.logOut,
                          title: 'Sign out',
                          titleColor: context.colors.error,
                          onTap: () => confirmSignOut(rowContext, ref),
                        ),
                      ),
                    ],
                  ),
                  if (packageInfo.hasData)
                    _VersionFooter(
                      version: packageInfo.data!.version,
                      buildNumber: packageInfo.data!.buildNumber,
                    ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _VersionFooter extends StatelessWidget {
  const _VersionFooter({required this.version, required this.buildNumber});

  final String version;
  final String buildNumber;

  @override
  Widget build(BuildContext context) {
    final label = buildNumber.isEmpty
        ? 'v$version'
        : 'v$version ($buildNumber)';
    return SafeArea(
      top: false,
      child: Center(
        child: Semantics(
          button: true,
          onTapHint: 'Copy version',
          child: InkWell(
            borderRadius: BorderRadius.circular(Grid.xs),
            onTap: () =>
                copyToClipboard(context, label, message: 'Version copied'),
            // Keep the text where it was and grow the tap target downward
            // to the platform minimum.
            child: ConstrainedBox(
              constraints: const BoxConstraints(
                minHeight: kMinInteractiveDimension,
              ),
              child: Padding(
                padding: const EdgeInsets.fromLTRB(
                  Grid.xs,
                  Grid.xxs,
                  Grid.xs,
                  Grid.xs,
                ),
                child: Text(
                  label,
                  style: context.textTheme.bodySmall?.copyWith(
                    color: context.colors.onSurfaceVariant.withValues(
                      alpha: 0.6,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Trailing affordance shared by the rows that push a picker page.
class _RowChevron extends StatelessWidget {
  const _RowChevron();

  @override
  Widget build(BuildContext context) {
    return Icon(
      BuzzIcons.chevronRight,
      size: 18,
      color: context.colors.onSurfaceVariant,
    );
  }
}

class _ChatSettings extends ConsumerWidget {
  const _ChatSettings();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final verified = ref.watch(verifiedNamesEnabledProvider);
    final full = verified && ref.watch(showFullNamesProvider);
    return Column(
      children: [
        const _FollowUpSetting(),
        if (verified)
          AppListCard(
            verticalPadding: Grid.twelve,
            children: [
              BuzzSettingMenu<bool>(
                controlKey: const ValueKey('show-people-by'),
                grouped: true,
                enabled: true,
                label: 'Show people by',
                value: full,
                valueLabel: full ? 'Full name' : 'Username',
                options: const [
                  BuzzSettingMenuOption(label: 'Username', value: false),
                  BuzzSettingMenuOption(label: 'Full name', value: true),
                ],
                onSelected: ref.read(showFullNamesProvider.notifier).select,
              ),
            ],
          ),
      ],
    );
  }
}

class _FollowUpSetting extends ConsumerWidget {
  const _FollowUpSetting();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final queued = ref.watch(followUpBehavior);
    return AppListCard(
      verticalPadding: Grid.twelve,
      children: [
        BuzzSettingMenu<bool>(
          controlKey: const ValueKey('follow-up-behavior'),
          grouped: true,
          enabled: true,
          label: 'Follow-up behavior',
          value: queued,
          valueLabel: queued ? 'Queue' : 'Send immediately',
          options: const [
            BuzzSettingMenuOption(label: 'Send immediately', value: false),
            BuzzSettingMenuOption(label: 'Queue', value: true),
          ],
          onSelected: ref.read(followUpBehavior.notifier).setQueued,
        ),
      ],
    );
  }
}
