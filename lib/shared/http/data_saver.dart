import 'package:flutter/services.dart';

/// Check the current network immediately before each speculative download.
/// A missing bridge or failed query leaves explicit zoom available.
Future<bool> isDataSaverOn() async {
  try {
    return await const MethodChannel(
          'buzz/data_saver',
        ).invokeMethod<bool>('isOn') ??
        true;
  } on MissingPluginException {
    return true;
  } on PlatformException {
    return true;
  }
}
