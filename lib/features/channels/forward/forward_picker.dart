import 'package:flutter/material.dart';
import 'package:flutter_hooks/flutter_hooks.dart';

import '../../../shared/theme/buzz_icons.dart';
import '../../../shared/theme/theme.dart';
import '../../../shared/widgets/app_list_card_item.dart';
import '../../../shared/widgets/app_list_inset.dart';
import '../../../shared/widgets/avatar_image.dart';
import '../../../shared/widgets/buzz_loading_indicator.dart';
import 'forward_models.dart';

/// Where a forward goes: recent conversations before anything is typed, and
/// people or agents once a name is. Pure widgets over [ForwardPickerData], so
/// another host can drive them from its own data.
class ForwardPicker extends HookWidget {
  const ForwardPicker({
    super.key,
    required this.data,
    required this.picked,
    required this.maxPeople,
    required this.onQueryChanged,
    required this.onChoose,
    required this.onPickPerson,
    required this.onRemovePerson,
    required this.onRetrySearch,
  });

  final ForwardPickerData data;

  /// The people already chosen, shown as chips in the search field.
  final List<ForwardPerson> picked;
  final int maxPeople;
  final ValueChanged<String> onQueryChanged;

  /// A conversation, Bestie or New Solo chat was tapped.
  final ValueChanged<ForwardTarget> onChoose;
  final ValueChanged<ForwardPerson> onPickPerson;
  final ValueChanged<ForwardPerson> onRemovePerson;
  final VoidCallback onRetrySearch;

  @override
  Widget build(BuildContext context) {
    final controller = useTextEditingController();
    final focus = useFocusNode();
    final full = picked.length >= maxPeople;
    // Chosen people narrow the list to people: a DM is the only place a
    // forward to several of them can go.
    final choosingPeople = picked.isNotEmpty;
    final pickedKeys = {for (final p in picked) p.pubkey};
    final people = [
      for (final p in data.people)
        if (!pickedKeys.contains(p.pubkey)) p,
    ];

    final rows = <Widget Function(BuildContext)>[];
    void section(String title, List<Widget> items) {
      if (items.isEmpty) return;
      rows.add(
        (context) => Padding(
          padding: const EdgeInsets.fromLTRB(
            Grid.half,
            Grid.xs,
            Grid.half,
            Grid.half,
          ),
          child: Text(
            title,
            style: context.textTheme.labelLarge?.copyWith(
              color: context.colors.onSurfaceVariant,
            ),
          ),
        ),
      );
      for (var i = 0; i < items.length; i++) {
        final item = items[i];
        rows.add(
          (_) => AppListCardItem(
            index: i,
            itemCount: items.length,
            dividerIndent: Grid.xs + 40 + Grid.xs,
            child: item,
          ),
        );
      }
    }

    if (!choosingPeople) {
      final pinned = [
        if (data.newSolo != null)
          _TargetRow(
            key: const Key('forward-new-solo'),
            icon: BuzzIcons.sparkles,
            title: data.newSolo!.label,
            subtitle: 'With ${data.newSolo!.agent.label}',
            onTap: () => onChoose(data.newSolo!),
          ),
        if (data.bestie != null)
          _TargetRow(
            key: const Key('forward-bestie'),
            icon: BuzzIcons.messageCircle,
            title: data.bestie!.label,
            onTap: () => onChoose(data.bestie!),
          ),
      ];
      section('Start', pinned);
      section('Recent', [
        for (final c in data.conversations)
          _TargetRow(
            key: Key('forward-row-${c.id}'),
            icon: switch (c.kind) {
              ForwardConversationKind.solo => BuzzIcons.messageCircle,
              ForwardConversationKind.dm => BuzzIcons.users,
              ForwardConversationKind.channel =>
                c.isPrivate ? BuzzIcons.lock : BuzzIcons.hash,
            },
            title: c.label,
            onTap: () => onChoose(ForwardConversationTarget(c)),
          ),
      ]);
    }
    section('People', [
      if (!full)
        for (final p in people)
          ListTile(
            key: Key('forward-person-${p.pubkey}'),
            leading: _Avatar(person: p),
            title: Text(p.label, maxLines: 1, overflow: TextOverflow.ellipsis),
            subtitle: p.detail == null
                ? null
                : Text(p.detail!, maxLines: 1, overflow: TextOverflow.ellipsis),
            onTap: () {
              onPickPerson(p);
              controller.clear();
              onQueryChanged('');
              focus.requestFocus();
            },
          ),
    ]);

    final empty = rows.isEmpty;
    return Padding(
      padding: const EdgeInsets.fromLTRB(Grid.gutter, 0, Grid.gutter, 0),
      child: CustomScrollView(
        shrinkWrap: true,
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        slivers: [
          SliverToBoxAdapter(
            child: _SearchField(
              controller: controller,
              focus: focus,
              picked: picked,
              onChanged: onQueryChanged,
              onRemove: (p) {
                onRemovePerson(p);
                focus.requestFocus();
              },
            ),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: Grid.xs)),
          if (full)
            const SliverToBoxAdapter(
              child: _Note('A DM holds up to nine people, including you.'),
            ),
          if (data.searching && people.isEmpty)
            const SliverToBoxAdapter(
              child: SizedBox(
                height: 64,
                child: Center(
                  child: BuzzLoadingIndicator(
                    size: 28,
                    semanticLabel: 'Searching people',
                  ),
                ),
              ),
            ),
          if (data.searchFailed)
            SliverToBoxAdapter(
              child: ListTile(
                key: const Key('forward-search-error'),
                title: Text(
                  'Could not search community people.',
                  style: context.textTheme.bodySmall?.copyWith(
                    color: context.colors.error,
                  ),
                ),
                trailing: TextButton(
                  onPressed: onRetrySearch,
                  child: const Text('Retry'),
                ),
              ),
            ),
          if (empty && !data.searching && !data.searchFailed && !full)
            SliverToBoxAdapter(
              child: _Note(
                choosingPeople
                    ? 'Type a name to add more people or agents.'
                    : 'No matching conversations, people or agents.',
              ),
            ),
          SliverList.builder(
            itemCount: rows.length,
            itemBuilder: (context, i) => rows[i](context),
          ),
          const SliverToBoxAdapter(child: SizedBox(height: Grid.xs)),
        ],
      ),
    );
  }
}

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

class _SearchField extends StatelessWidget {
  const _SearchField({
    required this.controller,
    required this.focus,
    required this.picked,
    required this.onChanged,
    required this.onRemove,
  });

  final TextEditingController controller;
  final FocusNode focus;
  final List<ForwardPerson> picked;
  final ValueChanged<String> onChanged;
  final ValueChanged<ForwardPerson> onRemove;

  @override
  Widget build(BuildContext context) {
    return GestureDetector(
      behavior: HitTestBehavior.translucent,
      onTap: focus.requestFocus,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: Grid.xl),
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: context.colors.surface,
            border: Border.all(color: context.colors.outlineVariant),
            borderRadius: BorderRadius.circular(Radii.container),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: Grid.twelve,
              vertical: Grid.xxs,
            ),
            child: Wrap(
              spacing: 6,
              runSpacing: 6,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                for (final person in picked)
                  _Chip(person: person, onRemove: () => onRemove(person)),
                SizedBox(
                  width: picked.isEmpty ? 240 : 120,
                  child: TextField(
                    key: const Key('forward-search'),
                    controller: controller,
                    focusNode: focus,
                    autofocus: true,
                    autocorrect: false,
                    enableSuggestions: false,
                    onChanged: onChanged,
                    decoration: InputDecoration(
                      hintText: picked.isEmpty
                          ? 'Search conversations and people'
                          : null,
                      border: InputBorder.none,
                      enabledBorder: InputBorder.none,
                      focusedBorder: InputBorder.none,
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        vertical: Grid.half,
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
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
