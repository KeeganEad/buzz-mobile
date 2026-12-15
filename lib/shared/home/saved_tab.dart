import 'package:shared_preferences/shared_preferences.dart';

/// The preference holding the name of the last top-level tab chosen, which a
/// cold launch reopens.
const savedTabKey = 'buzz-home-tab.v1';

/// Whether a cold launch opens on Home, which it does unless another tab was
/// saved.
bool launchesOnHome(SharedPreferences prefs) => !const {
  'messages',
  'activity',
  'agents',
}.contains(prefs.getString(savedTabKey));
