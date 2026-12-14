import Flutter
import UIKit

/// iOS interactive keyboard dismissal for Flutter message lists.
///
/// UIKit moves the real keyboard with the finger only for a `UIScrollView`
/// whose `keyboardDismissMode` is `.interactive`, and Flutter's lists aren't
/// scroll views. So a hidden scroll view lends its pan recognizer to the
/// Flutter view: the recognizer sees the same touches as Flutter, without
/// cancelling or delaying them, and is cancelled before it reaches the
/// keyboard unless Dart reports a finger on a message list. UIKit then runs
/// its own dismissal: the keyboard tracks
/// the finger, and on release finishes closing (resigning Flutter's text
/// input, which unfocuses the field) or springs back.
///
/// The engine hears nothing while the keyboard moves, so the keyboard's live
/// top, read from `keyboardLayoutGuide` each frame, goes to Dart as `inset`
/// until the keyboard settles, and layout follows it.
final class InteractiveKeyboardCoordinator: NSObject {
  /// Frames the keyboard must hold still after release before the engine's
  /// own insets take over again.
  private static let settleFrames = 6
  /// How far above the keyboard an unarmed pan is cancelled.
  private static let armMargin: CGFloat = 44

  private let channel: FlutterMethodChannel
  private let scrollView = DismissScrollView()
  private let tracker = UIView()
  private weak var hostView: UIView?
  private var displayLink: CADisplayLink?
  private var lastInset: CGFloat?
  private var stillFrames = 0

  init(messenger: FlutterBinaryMessenger, parentViewController: UIViewController) {
    channel = FlutterMethodChannel(
      name: "buzz/interactive_keyboard", binaryMessenger: messenger)
    super.init()
    let host = parentViewController.view!
    hostView = host
    host.keyboardLayoutGuide.usesBottomSafeArea = false

    tracker.isUserInteractionEnabled = false
    tracker.isHidden = true
    tracker.translatesAutoresizingMaskIntoConstraints = false
    host.addSubview(tracker)
    NSLayoutConstraint.activate([
      tracker.leadingAnchor.constraint(equalTo: host.leadingAnchor),
      tracker.widthAnchor.constraint(equalToConstant: 1),
      tracker.heightAnchor.constraint(equalToConstant: 1),
      tracker.bottomAnchor.constraint(equalTo: host.keyboardLayoutGuide.topAnchor),
    ])

    scrollView.keyboardDismissMode = .interactive
    scrollView.alwaysBounceVertical = true
    scrollView.showsVerticalScrollIndicator = false
    scrollView.backgroundColor = .clear
    scrollView.frame = host.bounds
    scrollView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    host.insertSubview(scrollView, at: 0)
    let pan = scrollView.panGestureRecognizer
    pan.cancelsTouchesInView = false
    pan.delaysTouchesBegan = false
    pan.delaysTouchesEnded = false
    pan.addTarget(self, action: #selector(panChanged(_:)))
    host.addGestureRecognizer(pan)

    channel.setMethodCallHandler { [weak self] call, result in
      guard let self else { return result(nil) }
      switch call.method {
      case "setArmed":
        self.scrollView.armed = call.arguments as! Bool
      default:
        return result(FlutterMethodNotImplemented)
      }
      result(nil)
    }
  }

  deinit {
    channel.setMethodCallHandler(nil)
    displayLink?.invalidate()
    let pan = scrollView.panGestureRecognizer
    pan.view?.removeGestureRecognizer(pan)
    scrollView.removeFromSuperview()
    tracker.removeFromSuperview()
  }

  @objc private func panChanged(_ pan: UIPanGestureRecognizer) {
    if pan.state == .changed, !scrollView.armed, isNearKeyboard(pan) {
      // Dart's "finger on a message list" arrives a few milliseconds after
      // the pan can begin, so the pan always begins and is cancelled here,
      // before UIKit moves the keyboard, when no list armed it.
      pan.isEnabled = false
      pan.isEnabled = true
      return
    }
    if pan.state == .began, displayLink == nil {
      lastInset = nil
      stillFrames = 0
      let link = CADisplayLink(target: self, selector: #selector(frame))
      link.add(to: .main, forMode: .common)
      displayLink = link
    }
    if pan.state == .ended || pan.state == .cancelled || pan.state == .failed {
      // The scroll view's bounce never shows, but reset it for the next drag.
      scrollView.setContentOffset(.zero, animated: false)
    }
  }

  /// UIKit starts moving the keyboard once the finger reaches its top.
  private func isNearKeyboard(_ pan: UIPanGestureRecognizer) -> Bool {
    guard let host = hostView else { return true }
    return pan.location(in: host).y > tracker.frame.maxY - Self.armMargin
  }

  @objc private func frame() {
    guard let host = hostView else { return stop() }
    host.layoutIfNeeded()
    let top = tracker.layer.presentation()?.frame.maxY ?? tracker.frame.maxY
    let inset = max(0, host.bounds.height - top)
    let fingerDown = [.began, .changed].contains(scrollView.panGestureRecognizer.state)
    if inset != lastInset {
      lastInset = inset
      stillFrames = 0
      channel.invokeMethod("inset", arguments: Double(inset))
    } else if !fingerDown {
      stillFrames += 1
      if stillFrames >= Self.settleFrames { stop() }
    }
  }

  private func stop() {
    displayLink?.invalidate()
    displayLink = nil
    if lastInset != nil {
      channel.invokeMethod("inset", arguments: nil)
    }
    lastInset = nil
  }
}

/// Lends its pan recognizer to the Flutter view, recognizing alongside every
/// other recognizer.
private final class DismissScrollView: UIScrollView {
  /// Whether Dart reports a finger on a message list.
  var armed = false

  /// Never takes touches itself; Flutter's view keeps receiving them.
  override func point(inside point: CGPoint, with event: UIEvent?) -> Bool { false }

  func gestureRecognizer(
    _ gestureRecognizer: UIGestureRecognizer,
    shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
  ) -> Bool {
    true
  }
}
