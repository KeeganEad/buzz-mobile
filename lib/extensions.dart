import 'package:buzz_extension_api/buzz_extension_api.dart';

/// The extensions compiled into this build, in navigation order.
///
/// This file is the build's extension seam. A distributor that ships its own
/// build replaces this one file, at build time, with one that imports its
/// extension packages and lists them here, and adds those packages to the
/// app's dependencies. Nothing else in the app changes, and nothing is loaded
/// at runtime. Keep this file free of other imports so a replacement needs
/// only its own. See docs/adr/0009-build-time-extensions.md.
List<BuzzExtension> buzzExtensions() => const [];
