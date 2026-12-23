import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:hooks_riverpod/hooks_riverpod.dart';

const _channel = MethodChannel('buzz/data_saver');

/// Whether the user asked the device to use less data on its current
/// network: iOS Low Data Mode, or on Android, Data Saver or a Wi-Fi network
/// marked metered. Cellular alone doesn't count. Downloads the user didn't
/// ask for, such as originals fetched ahead of a zoom, should wait while
/// it's on. When the native side answers with an error it counts as on, so
/// a broken check never spends the user's data. A host with no native side
/// at all, such as a widget test, counts as off.
Future<bool> isDataSaverOn() async {
  try {
    return await _channel.invokeMethod<bool>('isOn') ?? true;
  } on MissingPluginException {
    return false;
  } on Object {
    return true;
  }
}

/// The latest [isDataSaverOn] answer, shared so widgets don't each ask the
/// platform: null until the first answer. It refreshes when the app resumes,
/// since the setting changes outside the app. Call [DataSaver.refresh] for a
/// fresh answer before a download the user didn't ask for.
final dataSaverProvider = NotifierProvider<DataSaver, bool?>(DataSaver.new);

class DataSaver extends Notifier<bool?> {
  @override
  bool? build() {
    final listener = AppLifecycleListener(onResume: () => unawaited(refresh()));
    ref.onDispose(listener.dispose);
    unawaited(refresh());
    return null;
  }

  Future<bool> refresh() async {
    final on = await isDataSaverOn();
    if (ref.mounted) state = on;
    return on;
  }
}
