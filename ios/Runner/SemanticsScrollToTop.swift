import UIKit

/// Keeps the status-bar tap working while Flutter's accessibility views exist.
///
/// UIKit sends "scroll to top" only when exactly one scroll view in the window
/// asks for it. Flutter asks with its own status-bar view, and each scroll view
/// it creates for accessibility asks too, so the tap was dropped whenever one
/// of those was on screen. Flutter's own view handles the tap for every list.
enum SemanticsScrollToTop {
  /// The engine's scroll view for a scrollable accessibility node.
  static let engineClassName = "FlutterSemanticsScrollView"

  static func install() {
    guard let type = NSClassFromString(engineClassName) else { return }
    install(on: type)
  }

  /// Makes every instance of `type` give up the tap when it joins a window.
  static func install(on type: AnyClass) {
    guard type.isSubclass(of: UIScrollView.self) else { return }
    let selector = #selector(UIView.didMoveToWindow)
    guard let method = class_getInstanceMethod(type, selector) else { return }
    typealias Original = @convention(c) (UIView, Selector) -> Void
    let original = unsafeBitCast(method_getImplementation(method), to: Original.self)
    let block: @convention(block) (UIView) -> Void = { view in
      original(view, selector)
      (view as? UIScrollView)?.scrollsToTop = false
    }
    let replacement = imp_implementationWithBlock(block)
    // Add an override when the class inherits the method, so UIView keeps its own.
    if !class_addMethod(type, selector, replacement, method_getTypeEncoding(method)) {
      method_setImplementation(method, replacement)
    }
  }
}
