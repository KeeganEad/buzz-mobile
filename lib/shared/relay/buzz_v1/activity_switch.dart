import 'package:flutter/foundation.dart';

/// Relay unreads are built in only with `--dart-define=BUZZ_V1_ACTIVITY=true`.
///
/// Off by default because the relay starts a person's unread tracking at
/// their first list read and counts nothing older as unread: a background
/// read before any screen shows relay unreads would hide what is unread on
/// NIP-RS today when a later build switches over.
class BuzzV1ActivitySwitch {
  static const _built = bool.fromEnvironment('BUZZ_V1_ACTIVITY');

  @visibleForTesting
  static bool? debugEnabledOverride;

  static bool get enabled => debugEnabledOverride ?? _built;
}
