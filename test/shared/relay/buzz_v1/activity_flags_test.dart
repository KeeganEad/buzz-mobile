import 'package:buzz/shared/relay/buzz_v1/activity_flags.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const key = 'abc|https://relay.example.org';
  const pref = 'buzz-v1-activity-steps.v1:$key';

  test('nothing saved reads as no step run; a save reads back', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final flags = PrefsActivityFlagStorage(prefs, key);
    expect(flags.load(), const ActivityFlags());
    flags.save(const ActivityFlags(carried: true));
    expect(
      PrefsActivityFlagStorage(prefs, key).load(),
      const ActivityFlags(carried: true),
    );
    const all = ActivityFlags(mutesMoved: true, carried: true);
    flags.save(all);
    expect(prefs.getStringList(pref), ['mutesMoved', 'carried']);
    expect(PrefsActivityFlagStorage(prefs, key).load(), all);
    // Another list's flags are its own.
    expect(
      PrefsActivityFlagStorage(prefs, 'other').load(),
      const ActivityFlags(),
    );
  });

  test('a value that can\'t be read is unknown, not a first start', () async {
    SharedPreferences.setMockInitialValues({pref: 3});
    final prefs = await SharedPreferences.getInstance();
    expect(PrefsActivityFlagStorage(prefs, key).load(), isNull);
  });

  test('a step name this build doesn\'t know is ignored', () async {
    SharedPreferences.setMockInitialValues({
      pref: ['carried', 'later-step'],
    });
    final prefs = await SharedPreferences.getInstance();
    expect(
      PrefsActivityFlagStorage(prefs, key).load(),
      const ActivityFlags(carried: true),
    );
  });
}
