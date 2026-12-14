# Local packages

Local Dart packages the app depends on by `path:`.

## Extension API

`buzz_extension_api` is the API a build-time extension builds on and the
only part of the app it should import. It depends on nothing but the Flutter
SDK, so an extension package can build against it without the app, and
`package:buzz_extension_api/testing.dart` gives extensions a fake host for
their own tests. Changes to it are changes to a contract with code outside
this repository. Its types can't be implemented outside the package, so
members can be added; give each one added to `BuzzExtension` a default.
Record every change in meaning in its `CHANGELOG.md` and bump the version:
a `0.x` minor for anything that could break an extension. See
[ADR 0009](../docs/adr/0009-build-time-extensions.md), which also describes
how a distributor's build depends on it. It isn't published to pub.dev, so
an extension depends on it from this repository by git, pinned to a tag or
commit, never by version alone, which pub would look up on pub.dev. In the
app, a `pubspec_overrides.yaml` path override points every extension at this
copy, and pub fails without it.

## Native packages

Local Dart packages that wrap a native C library through `dart:ffi`. Each one
compiles its library from vendored source with a Dart build hook
(`hook/build.dart`), so Flutter's native assets support builds it for every
target (iOS, Android, and the host for `flutter test`). No Swift package, Gradle
or CMake plugin wiring is involved.

### Layout

```
packages/<name>/
  pubspec.yaml          # depends on hooks, code_assets, native_toolchain_c, ffi
  hook/build.dart       # CBuilder.library over the vendored sources
  third_party/<lib>/    # pinned upstream subset + VENDORED.md (tag, sha256)
  src/*.c               # optional shims when the upstream API needs adapting
  lib/src/bindings.dart # @Native leaf bindings, @DefaultAsset = the hook's assetName
  lib/<name>.dart       # small typed Dart API that owns memory and validation
  test/                 # upstream test vectors where they exist
```

### Adding a library

1. Vendor the smallest source subset from a tagged upstream release and record
   the tag and tarball sha256 in `third_party/<lib>/VENDORED.md`. Do not edit
   vendored files.
2. Mirror the upstream build system's compile definitions in `hook/build.dart`.
3. Bind only the symbols the app needs. Mark calls `isLeaf: true` unless they
   call back into Dart, and keep callbacks in C shims so the bindings work in
   any isolate.
4. Add the package to `pubspec.yaml` as a `path:` dependency.

## Packages

- `buzz_extension_api`: build-time extension API.
- `buzz_secp256k1`: bitcoin-core/libsecp256k1 (BIP-340 Schnorr, ECDH).
