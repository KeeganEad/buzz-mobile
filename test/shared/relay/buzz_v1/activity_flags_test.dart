import 'package:buzz/shared/relay/buzz_v1/activity_flags.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';

void main() {
  const key = 'abc|https://relay.example.org';
  const pref = 'buzz-v1-activity-steps.v1:$key';

  test('nothing saved reads as no step run; a save reads back', () async {
    SharedPreferences.setMockInitialValues({});
    final prefs = await SharedPreferences.getInstance();
    final flags = PrefsActivityFlagStorage(prefs, key);
    expect(flags.load(), const ActivityFlags());
    expect(await flags.save(const ActivityFlags(carried: true)), isTrue);
    expect(
      PrefsActivityFlagStorage(prefs, key).load(),
      const ActivityFlags(carried: true),
    );
    const all = ActivityFlags(mutesMoved: true, carried: true);
    expect(await flags.save(all), isTrue);
    expect(prefs.getStringList(pref), ['mutesMoved', 'carried']);
    expect(PrefsActivityFlagStorage(prefs, key).load(), all);
    // Another list's flags are its own.
    expect(
      PrefsActivityFlagStorage(prefs, 'other').load(),
      const ActivityFlags(),
    );
  });

  test(
    'a malformed or duplicate journal cannot start a new migration',
    () async {
      for (final records in [
        ['migration.v1:{'],
        ['migration.v1:{"pending":{"a":1}}'],
        ['migration.v1:{}', 'migration.v1:{}'],
      ]) {
        SharedPreferences.setMockInitialValues({pref: records});
        final prefs = await SharedPreferences.getInstance();
        final storage = PrefsActivityFlagStorage(prefs, key);
        expect(storage.load(), isNull);
        expect(await storage.save(const ActivityFlags(carried: true)), isFalse);
        expect(prefs.getStringList(pref), records);
      }
    },
  );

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
    final storage = PrefsActivityFlagStorage(prefs, key);
    expect(await storage.save(const ActivityFlags(mutesMoved: true)), isTrue);
    expect(prefs.getStringList(pref), contains('later-step'));
  });

  test('a write the platform refuses or fails says so, and a fresh read '
      'still finds what was saved before', () async {
    final previous = SharedPreferencesStorePlatform.instance;
    addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
    for (final store in [_RefusingStore(), _ThrowingStore()]) {
      for (final before in [null, const ActivityFlags(mutesMoved: true)]) {
        SharedPreferences.setMockInitialValues({});
        final prefs = await SharedPreferences.getInstance();
        final flags = PrefsActivityFlagStorage(prefs, key);
        if (before != null) expect(await flags.save(before), isTrue);
        SharedPreferencesStorePlatform.instance = store;
        const all = ActivityFlags(mutesMoved: true, carried: true);
        expect(await flags.save(all), isFalse);
        expect(
          PrefsActivityFlagStorage(prefs, key).load(),
          before ?? const ActivityFlags(),
        );
        SharedPreferencesStorePlatform.instance = previous;
      }
    }
  });
}

/// A platform store whose writes report failure.
class _RefusingStore extends InMemorySharedPreferencesStore {
  _RefusingStore() : super.empty();

  @override
  Future<bool> setValue(String valueType, String key, Object value) async =>
      false;

  @override
  Future<bool> remove(String key) async => false;
}

/// A platform store whose writes throw.
class _ThrowingStore extends InMemorySharedPreferencesStore {
  _ThrowingStore() : super.empty();

  @override
  Future<bool> setValue(String valueType, String key, Object value) =>
      Future.error(StateError('disk full'));

  @override
  Future<bool> remove(String key) => Future.error(StateError('disk full'));
}
