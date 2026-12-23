import 'package:hooks_riverpod/hooks_riverpod.dart';
import '../theme/theme_provider.dart';

const namePreferenceKey = 'buzz-name-preference.v1';

/// Engines without device preferences use the community's default label.
final showFullNamesProvider = NotifierProvider<ShowFullNames, bool>(
  ShowFullNames.new,
);

class ShowFullNames extends Notifier<bool> {
  ShowFullNames([this.initial = false]);
  final bool initial;

  @override
  bool build() => initial;

  Future<void> select(bool full) async {
    if (state == full) return;
    state = full;
    try {
      await ref
          .read(savedPrefsProvider)
          .setString(namePreferenceKey, full ? 'full-name' : 'username');
    } on Exception {
      // Keep the selection for this session if device storage is unavailable.
    }
  }
}
