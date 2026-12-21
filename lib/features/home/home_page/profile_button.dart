part of '../home_page.dart';

class _AndroidProfileButton extends StatelessWidget {
  const _AndroidProfileButton({
    required this.profile,
    required this.openSettings,
    required this.mayCover,
  });
  final NavigationProfile profile;
  final VoidCallback openSettings;
  final bool Function() mayCover;

  @override
  Widget build(BuildContext context) {
    Widget avatar([double size = buzzNavigationAvatarSize]) =>
        profile.avatar == null
        ? const Icon(BuzzIcons.user)
        : ClipOval(
            child: Image.memory(profile.avatar!, width: size, height: size),
          );
    final trigger = Material(
      color: lightHeaderFill(context) ?? context.buzz.surfaceApp,
      shape: CircleBorder(side: headerButtonStroke(context)),
      child: Center(child: avatar()),
    );
    List<PopupMenuEntry<VoidCallback>> items(BuildContext _) => !mayCover()
        ? []
        : [
            PopupMenuItem(
              value: openSettings,
              height: 72,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Row(
                children: [
                  SizedBox.square(
                    dimension: 40,
                    child: Stack(
                      fit: StackFit.expand,
                      children: [
                        ClipPath(
                          clipper: const _ProfilePresenceClipper(),
                          child: avatar(40),
                        ),
                        Positioned(
                          left: 26.5,
                          top: 26.5,
                          width: 13,
                          height: 13,
                          child: DecoratedBox(
                            key: const ValueKey('profile-presence-dot'),
                            decoration: BoxDecoration(
                              shape: BoxShape.circle,
                              color: Color(profile.presenceColor),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 12),
                  Flexible(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          profile.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                        Text(
                          profile.presence,
                          style: context.textTheme.bodySmall,
                        ),
                      ],
                    ),
                  ),
                ],
              ),
            ),
            PopupMenuItem(
              value: openSettings,
              padding: EdgeInsets.zero,
              child: Ink(
                height: 52,
                decoration: BoxDecoration(
                  color: context.buzz.surfacePopover,
                  borderRadius: BorderRadius.circular(Radii.row),
                ),
                child: const Row(
                  children: [
                    SizedBox(width: 16),
                    Icon(BuzzIcons.settings, size: 22),
                    SizedBox(width: 12),
                    Text('Settings'),
                  ],
                ),
              ),
            ),
          ];
    return SizedBox.square(
      dimension: androidNavigationActionSize,
      child: HeaderMenuButton<VoidCallback>(
        tooltip: 'Your profile',
        color: context.buzz.surfaceApp,
        itemBuilder: items,
        onSelected: (action) => action(),
        child: trigger,
      ),
    );
  }
}

// Fixed 40 dp menu avatar. Rounded joins follow iOS avatarBadgePath
// around the 10 dp radius cutout centered at (33, 33).
class _ProfilePresenceClipper extends CustomClipper<Path> {
  const _ProfilePresenceClipper();
  @override
  Path getClip(Size size) => Path()
    ..moveTo(35.97, 23.45)
    ..cubicTo(37.31, 23.87, 39.38, 25.15, 39.64, 23.77)
    ..arcToPoint(
      const Offset(23.77, 39.64),
      radius: const Radius.circular(20),
      largeArc: true,
      clockwise: false,
    )
    ..cubicTo(25.15, 39.38, 23.87, 37.31, 23.45, 35.97)
    ..arcToPoint(const Offset(35.97, 23.45), radius: const Radius.circular(10))
    ..close();
  @override
  bool shouldReclip(_ProfilePresenceClipper oldClipper) => false;
}
