import Flutter
import UIKit

final class BuzzSwitchFactory: NSObject, FlutterPlatformViewFactory {
  private let messenger: FlutterBinaryMessenger

  init(messenger: FlutterBinaryMessenger) {
    self.messenger = messenger
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier id: Int64, arguments args: Any?) -> FlutterPlatformView {
    BuzzSwitchView(frame: frame, id: id, messenger: messenger, options: args)
  }
}

private final class BuzzSwitchView: NSObject, FlutterPlatformView {
  private let container: UIView
  private let control = UISwitch()
  // Flutter's hidden switch can't paint its keyboard focus ring.
  private let ring = UIView()
  // Keeps the ring just outside the switch and inside Flutter's 64 x 48 slot.
  private let ringOutset: CGFloat = 4
  private let channel: FlutterMethodChannel

  init(frame: CGRect, id: Int64, messenger: FlutterBinaryMessenger, options: Any?) {
    container = UIView(frame: frame)
    channel = FlutterMethodChannel(name: "buzz/switch/\(id)", binaryMessenger: messenger)
    super.init()
    // Flutter merges the switch state with the row's title and action.
    container.accessibilityElementsHidden = true
    container.addSubview(control)
    container.addSubview(ring)
    control.translatesAutoresizingMaskIntoConstraints = false
    ring.translatesAutoresizingMaskIntoConstraints = false
    ring.layer.borderWidth = 3
    ring.layer.borderColor = UIColor.tintColor.cgColor
    ring.layer.cornerRadius = control.intrinsicContentSize.height / 2 + ringOutset
    ring.isHidden = true
    NSLayoutConstraint.activate([
      control.centerXAnchor.constraint(equalTo: container.centerXAnchor),
      control.centerYAnchor.constraint(equalTo: container.centerYAnchor),
      ring.topAnchor.constraint(equalTo: control.topAnchor, constant: -ringOutset),
      ring.bottomAnchor.constraint(equalTo: control.bottomAnchor, constant: ringOutset),
      ring.leadingAnchor.constraint(equalTo: control.leadingAnchor, constant: -ringOutset),
      ring.trailingAnchor.constraint(equalTo: control.trailingAnchor, constant: ringOutset),
    ])
    container.isUserInteractionEnabled = false
    apply(options, animated: false)
    channel.setMethodCallHandler { [weak self] call, result in
      guard call.method == "update" else { return result(FlutterMethodNotImplemented) }
      self?.apply(call.arguments, animated: !UIAccessibility.isReduceMotionEnabled)
      result(nil)
    }
  }

  deinit { channel.setMethodCallHandler(nil) }

  func view() -> UIView { container }

  private func apply(_ options: Any?, animated: Bool) {
    guard let state = options as? [String: Any] else { return }
    control.overrideUserInterfaceStyle = state["dark"] as? Bool == true ? .dark : .light
    control.isEnabled = state["enabled"] as? Bool == true
    control.setOn(state["value"] as? Bool == true, animated: animated)
    ring.isHidden = state["focused"] as? Bool != true
  }
}
