part of '../profile_details.dart';

class _TeamStrip extends StatelessWidget {
  const _TeamStrip({
    super.key,
    required this.details,
    required this.onOpen,
    required this.horizontalInset,
  });
  final double horizontalInset;
  final ProfileDetails details;
  final ValueChanged<ProfileLead>? onOpen;

  @override
  Widget build(BuildContext context) {
    final peers = [...details.teammates]
      ..sort((a, b) => a.name.toLowerCase().compareTo(b.name.toLowerCase()));
    return SingleChildScrollView(
      padding: EdgeInsets.symmetric(horizontal: horizontalInset),
      scrollDirection: Axis.horizontal,
      child: Row(
        spacing: Grid.twelve,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final person in [?details.lead, ...peers])
            Builder(
              builder: (context) {
                final isLead = person == details.lead;
                final onTap =
                    onOpen != null && (isLead || person.pubkey != null)
                    ? () => onOpen!(person)
                    : null;
                return Semantics(
                  label: isLead ? '${person.name}, Lead' : person.name,
                  button: onTap != null,
                  onTap: onTap,
                  excludeSemantics: true,
                  child: InkWell(
                    onTap: onTap,
                    child: SizedBox(
                      width: 116,
                      child: Column(
                        children: [
                          ClipOval(
                            child: SizedBox.square(
                              dimension: teamPortraitSize,
                              child: _TeamPortrait(
                                person: person,
                                fallback: const Icon(BuzzIcons.user),
                              ),
                            ),
                          ),
                          const SizedBox(height: Grid.xxs),
                          Text(
                            person.name,
                            textAlign: TextAlign.center,
                            style: context.textTheme.bodyMedium,
                          ),
                          if (isLead)
                            Text(
                              'Lead',
                              style: context.textTheme.bodySmall?.copyWith(
                                color: context.colors.onSurfaceVariant,
                              ),
                            ),
                        ],
                      ),
                    ),
                  ),
                );
              },
            ),
        ],
      ),
    );
  }
}

class _TeamPortrait extends ConsumerWidget {
  const _TeamPortrait({required this.person, required this.fallback});

  final ProfileLead person;
  final Widget fallback;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final pubkey = person.pubkey?.toLowerCase();
    final profile = pubkey == null || pubkey.isEmpty
        ? null
        : ref.watch(userCacheProvider.select((profiles) => profiles[pubkey])) ??
              ref.read(userCacheProvider.notifier).get(pubkey);
    final url = profilePortraitUrl(profile?.avatarUrl, person.avatarUrl);
    return AvatarImageContent(
      imageUrl: parseAnimatedAvatarUrl(url)?.posterUrl ?? url,
      preferThumbnail: true,
      fallback: fallback,
    );
  }
}
