part of '../forward_picker.dart';

class _Note extends StatelessWidget {
  const _Note(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => SizedBox(
    height: 64,
    child: Center(
      child: Text(
        text,
        textAlign: TextAlign.center,
        style: context.textTheme.bodyMedium?.copyWith(
          color: context.colors.onSurfaceVariant,
        ),
      ),
    ),
  );
}

class _TargetRow extends StatelessWidget {
  const _TargetRow({
    super.key,
    required this.icon,
    required this.title,
    required this.onTap,
    this.subtitle,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => ListTile(
    leading: AppListRowIcon(icon),
    title: Text(title, maxLines: 1, overflow: TextOverflow.ellipsis),
    subtitle: subtitle == null
        ? null
        : Text(subtitle!, maxLines: 1, overflow: TextOverflow.ellipsis),
    onTap: onTap,
  );
}

class _Avatar extends StatelessWidget {
  const _Avatar({required this.person, this.radius = 20});

  final ForwardPerson person;
  final double radius;

  @override
  Widget build(BuildContext context) => AvatarImage(
    imageUrl: person.avatarUrl,
    radius: radius,
    backgroundColor: context.controlSurface,
    fallback: Text(
      person.label.isEmpty ? '?' : person.label.characters.first.toUpperCase(),
      style: context.textTheme.labelLarge?.copyWith(
        color: context.colors.onPrimaryContainer,
        fontWeight: FontWeight.w600,
      ),
    ),
    isAgent: person.isAgent,
  );
}

class _Chip extends StatelessWidget {
  const _Chip({required this.person, required this.onRemove});

  final ForwardPerson person;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    key: Key('forward-picked-${person.pubkey}'),
    constraints: const BoxConstraints(maxWidth: 224),
    child: SizedBox(
      height: 40,
      child: Material(
        color: context.colors.surfaceContainerHighest,
        shape: const StadiumBorder(),
        clipBehavior: Clip.antiAlias,
        child: Semantics(
          button: true,
          excludeSemantics: true,
          label: 'Remove ${person.label}',
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: onRemove,
            child: Padding(
              padding: const EdgeInsets.only(
                left: Grid.half,
                right: Grid.twelve,
              ),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  _Avatar(person: person, radius: 16),
                  const SizedBox(width: Grid.xxs),
                  Flexible(
                    child: Text(
                      person.label,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
