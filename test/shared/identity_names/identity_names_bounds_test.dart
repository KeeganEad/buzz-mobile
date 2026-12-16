import 'dart:math';

import 'package:buzz/shared/identity_names/identity_name_policy.dart';
import 'package:buzz/shared/identity_names/identity_names.dart';
import 'package:buzz/shared/profile/user_profile.dart';
import 'package:buzz/shared/utils/string_utils.dart';
import 'package:flutter_test/flutter_test.dart';

// Its own file: these tests fill the shared npub cache, after which every
// encoding a view repeats is a fresh bech32 encoding.

final _viewer = '1' * 64;

/// The contract's resolver over the whole [context].
Map<String, ResolvedIdentityName> _whole(
  IdentityNameSources sources,
  List<String> context, {
  Map<String, String> fallbackNames = const {},
}) => resolveIdentityNames(
  [
    for (final key in context)
      switch (fallbackNames[key]) {
        final name? => NamingIdentity(pubkey: key, name: name),
        null => sources.factFor(key)!,
      },
  ],
  viewer: sources.viewer,
  candidates: context,
);

/// Labels [keys] in turn, returning the labels and how many npubs that
/// encoded.
(Map<String, String>, int) _label(IdentityNames names, Iterable<String> keys) {
  final before = npubEncodings;
  final labels = {for (final key in keys) key: names.labelFor(key)};
  return (labels, npubEncodings - before);
}

void main() {
  setUpAll(() {
    for (var i = 0; npubCacheSize < npubCacheLimit; i++) {
      shortPubkey('0b${i.toRadixString(16).padLeft(62, '0')}');
    }
  });

  test('a crowded bucket encodes each of its keys once', () {
    // Unnamed keys sharing three hex digits are compared with each other,
    // which must not encode every one of them again for each lookup.
    final random = Random(240);
    String key() =>
        'c0d${[for (var i = 0; i < 61; i++) random.nextInt(16).toRadixString(16)].join()}';
    final members = [for (var i = 0; i < 64; i++) key(), _viewer];
    final outside = [for (var i = 0; i < 32; i++) key()];
    final sources = IdentityNameSources(
      viewer: _viewer,
      profiles: {_viewer: UserProfile(pubkey: _viewer, displayName: 'Logan')},
    );
    final names = sources.scope(members);

    final (labels, encoded) = _label(names, [...members, ...outside]);
    expect(encoded, 96);

    final compact = {
      for (final key in [...members, ...outside])
        if (key != _viewer) shortPubkey(key),
    };
    expect(compact, hasLength(96), reason: 'no compact npub collides');
    final whole = _whole(sources, members);
    for (final key in members) {
      expect(labels[key], whole[key]!.name);
    }
    for (final key in outside) {
      expect(labels[key], _whole(sources, [...members, key])[key]!.name);
    }
  });

  test('labelling every member after resolveAll costs one resolve', () {
    // The mention picker labels every member; a late namesake forces the
    // whole roster to be resolved, after which each label is read from it.
    String key(int i) => '${(0xa000 + i).toRadixString(16)}${'5' * 60}';
    final twins = ['d' * 64, 'e' * 64];
    final members = [for (var i = 0; i < 100; i++) key(i), _viewer, ...twins];
    final sources = IdentityNameSources(
      viewer: _viewer,
      profiles: {
        _viewer: UserProfile(pubkey: _viewer, displayName: 'Logan'),
        for (final twin in twins)
          twin: UserProfile(pubkey: twin, displayName: 'Scout'),
      },
    );

    var before = npubEncodings;
    sources.scope(members).resolveAll();
    final resolve = npubEncodings - before;
    // Each unnamed member's compact npub, and the twins' key suffixes.
    expect(resolve, 102);

    before = npubEncodings;
    final names = sources.scope(members)..resolveAll();
    final labels = {for (final key in members) key: names.labelFor(key)};
    expect(npubEncodings - before, resolve);

    final whole = _whole(sources, members);
    for (final key in members) {
      expect(labels[key], whole[key]!.name);
    }
  });

  test('choices named by their compact npub encode only their buckets', () {
    // Add Members passes each choice's picker label as its fallback name,
    // the choice's own compact npub when it has no profile name.
    String named(int i) => '${(0x2000 + i).toRadixString(16)}${'6' * 60}';
    String unnamed(int i) => '${(0x3000 + i).toRadixString(16)}${'6' * 60}';
    final choices = [for (var i = 0; i < 10; i++) '${'f' * 3}$i${'8' * 60}'];
    final roster = [
      for (var i = 0; i < 3000; i++) named(i),
      for (var i = 0; i < 256; i++) unnamed(i),
      _viewer,
    ];
    final fallbackNames = {
      for (var i = 0; i < 3000; i++) named(i): 'Member $i',
      for (final choice in choices) choice: shortPubkey(choice),
    };
    final sources = IdentityNameSources(viewer: _viewer);
    final names = sources.scope([
      ...roster,
      ...choices,
    ], fallbackNames: fallbackNames);

    final (labels, encoded) = _label(names, choices);
    expect(encoded, 0);

    final whole = _whole(sources, [
      ...roster,
      ...choices,
    ], fallbackNames: fallbackNames);
    for (final choice in choices) {
      expect(labels[choice], whole[choice]!.name);
    }
  });
}
