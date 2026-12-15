part of '../home_page.dart';

/// The shortcut that moves [by] communities along, or null when there is
/// nowhere to go. It asks the gate first, as every community switch does.
VoidCallback? _stepCommunity(
  WidgetRef ref,
  String? communityId,
  bool Function(_Intent) mayDisturb,
  int by,
) {
  if (OrganizationEnvironment.enabled) return null;
  final communities = ref.read(communityListProvider).value ?? const [];
  final active = communities.indexWhere((c) => c.id == communityId);
  if (communities.length < 2 || active < 0) return null;
  final target = communities[(active + by) % communities.length];
  return () => unawaited(_switchByKey(ref, mayDisturb, target.id));
}

/// Switches to the community at [index]; false when there is none, so the
/// key falls through.
bool _switchToCommunity(
  WidgetRef ref,
  bool Function(_Intent) mayDisturb,
  int index,
) {
  if (OrganizationEnvironment.enabled) return false;
  final communities = ref.read(communityListProvider).value ?? const [];
  if (index >= communities.length) return false;
  unawaited(_switchByKey(ref, mayDisturb, communities[index].id));
  return true;
}

Future<void> _switchByKey(
  WidgetRef ref,
  bool Function(_Intent) mayDisturb,
  String id,
) async {
  final context = ref.context;
  await ref
      .read(openChannelRoutesProvider)
      .waitForClosingChats(Navigator.of(context));
  if (!context.mounted || ModalRoute.of(context)?.isCurrent == false) return;
  if (!mayDisturb(const _SwitchCommunity())) return;
  await ref.read(communityListProvider.notifier).switchCommunity(id);
}
