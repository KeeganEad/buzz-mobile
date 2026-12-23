import Flutter
import Network

/// Answers whether the user asked iOS to use less data on the current
/// network: Low Data Mode, which iOS sets per Wi-Fi network and for cellular.
/// Cellular alone doesn't count; iOS reports that as `isExpensive`.
final class DataSaverPlugin {
  private let channel: FlutterMethodChannel
  private let monitor = NWPathMonitor()

  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "buzz/data_saver", binaryMessenger: messenger)
    // `currentPath` is only current while the monitor runs.
    monitor.start(queue: DispatchQueue(label: "xyz.block.buzz.data-saver"))
    channel.setMethodCallHandler { [monitor] call, result in
      guard call.method == "isOn" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(monitor.currentPath.isConstrained)
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
    monitor.cancel()
  }
}
