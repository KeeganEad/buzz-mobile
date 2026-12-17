part of '../profile_details.dart';

class _FactRows extends StatelessWidget {
  const _FactRows({required this.fields});
  final List<ProfileField> fields;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    spacing: Grid.xs,
    children: [
      for (final field in fields)
        _ArtworkFact(label: field.label, value: field.value),
    ],
  );
}

class _ArtworkFact extends StatelessWidget {
  const _ArtworkFact({
    required this.label,
    required this.value,
    this.onTap,
    this.copied = false,
  });
  final bool copied;
  final String label, value;
  final VoidCallback? onTap;
  @override
  Widget build(BuildContext context) {
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ProfileSectionLabel(label: label, opaqueTitle: true),
        const SizedBox(height: 4),
        Row(
          children: [
            Flexible(
              fit: onTap == null ? FlexFit.tight : FlexFit.loose,
              child: ProfileSectionLabel(
                label: value,
                fitTextWidth: onTap != null,
                messageTypography: true,
                body: true,
                textStyle: _profileBodyTextStyle,
              ),
            ),
            if (onTap != null)
              Padding(
                padding: const EdgeInsetsDirectional.only(start: Grid.half),
                child: Transform.translate(
                  offset: Offset(0, 2 / MediaQuery.devicePixelRatioOf(context)),
                  child: Icon(
                    copied ? BuzzIcons.check : BuzzIcons.copy,
                    size: 14,
                  ),
                ),
              ),
          ],
        ),
      ],
    );
    return onTap == null
        ? content
        : Semantics(
            button: true,
            child: InkWell(onTap: onTap, child: content),
          );
  }
}

class _ProfileRow extends StatelessWidget {
  const _ProfileRow({
    required this.icon,
    required this.label,
    required this.value,
    this.onCopy,
    this.onOpen,
    this.portrait,
  });
  final Widget? portrait;
  final IconData icon;
  final String label, value;
  final VoidCallback? onCopy, onOpen;
  @override
  Widget build(BuildContext context) {
    if (portrait case final avatar?) {
      return AppListRowRaw(
        leading: SizedBox.square(dimension: Grid.md, child: avatar),
        title: Text(label, style: context.textTheme.bodyLarge),
        subtitle: Text(
          value,
          style: context.textTheme.bodySmall?.copyWith(
            color: context.colors.onSurfaceVariant,
          ),
        ),
        trailing: onOpen == null
            ? null
            : const Icon(BuzzIcons.chevronRight, size: 18),
        onTap: onOpen,
      );
    }
    return AppListRow(
      icon: icon,
      title: label,
      subtitle: value.isEmpty ? null : value,
      trailing: onCopy == null ? null : const Icon(BuzzIcons.copy, size: 16),
      onTap: onCopy ?? onOpen,
    );
  }
}

const _aboutIconSize = 20.0;
Widget _aboutIconRow(
  BuildContext context,
  IconData icon,
  String label,
  String value, {
  bool afterBio = false,
  VoidCallback? onTap,
}) => Semantics(
  label: label,
  button: onTap == null ? null : true,
  onTap: onTap,
  value: value,
  excludeSemantics: true,
  child: InkWell(
    onTap: onTap,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 48),
      child: Padding(
        padding: EdgeInsets.only(
          top: afterBio ? 32 : 0,
          bottom: afterBio ? 16 : 0,
        ),
        child: Row(
          children: [
            Transform.translate(
              offset: const Offset(0, 1),
              child: Icon(icon, size: _aboutIconSize),
            ),
            const SizedBox(width: Grid.gutter),
            Flexible(
              child: ProfileSectionLabel(
                label: value,
                body: true,
                messageTypography: true,
                textStyle: _profileBodyTextStyle,
              ),
            ),
          ],
        ),
      ),
    ),
  ),
);

Widget _aboutDivider(BuildContext context) {
  final hairline = 1 / MediaQuery.devicePixelRatioOf(context);
  return Padding(
    padding: const EdgeInsetsDirectional.only(
      start: _aboutIconSize + Grid.gutter,
    ),
    child: Divider(
      height: hairline,
      thickness: hairline,
      color: context.colors.onSurface.withValues(alpha: .28),
    ),
  );
}
