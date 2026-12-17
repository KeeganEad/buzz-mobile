part of '../profile_details.dart';

class ProfileHeaderClock extends HookWidget {
  const ProfileHeaderClock({super.key, this.city, this.zoneName});
  final String? city;
  final String? zoneName;
  @override
  Widget build(BuildContext context) {
    final now = _useClock();
    final zone = _locations[zoneName];
    final label = [
      ?_displayLocation(city),
      if (zone != null)
        TimeOfDay.fromDateTime(tz.TZDateTime.from(now, zone)).format(context),
    ].join(' · ');
    if (label.isEmpty) return const SizedBox.shrink();
    final ios = Theme.of(context).platform == TargetPlatform.iOS;
    return Text(
      label,
      textAlign: TextAlign.center,
      style: context.textTheme.bodyMedium?.copyWith(
        color: ios ? context.colors.onSurface : context.colors.onSurfaceVariant,
      ),
    );
  }
}
