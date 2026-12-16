import Flutter
import SwiftUI
import UIKit

private struct NativeEmojiMediaBytesError: Error {}

/// Encoded image bytes from Flutter for a native view that decodes them
/// itself. Flutter serves them from the media disk cache that chat surfaces
/// share, or downloads them once, handling relay variants and auth.
/// Cancelling the task cancels the request. Pass a URL exactly as Flutter
/// spelled it: a `URL` round trip percent-encodes non-ASCII characters, and
/// Flutter's caches match the exact string.
enum NativeMediaBytes {
  @MainActor private static var nextRequestID = 0

  @MainActor
  static func load(_ url: String, over channel: FlutterMethodChannel) async throws -> Data {
    nextRequestID += 1
    let id = nextRequestID
    return try await withTaskCancellationHandler {
      try await withCheckedThrowingContinuation { continuation in
        channel.invokeMethod(
          "mediaBytes",
          arguments: ["id": id, "url": url]
        ) { result in
          guard let bytes = result as? FlutterStandardTypedData else {
            continuation.resume(throwing: NativeEmojiMediaBytesError())
            return
          }
          continuation.resume(returning: bytes.data)
        }
      }
    } onCancel: {
      Task { @MainActor in
        channel.invokeMethod("cancelMediaBytes", arguments: id)
      }
    }
  }
}

final class NativeEmojiPickerCoordinator: NSObject,
  UIAdaptivePresentationControllerDelegate
{
  private let channel: FlutterMethodChannel
  private static weak var activeCoordinator: NativeEmojiPickerCoordinator?
  private weak var parentViewController: UIViewController?
  private weak var presentedController: UIViewController?
  private var didNotifyDismissal = false
  private var isDismissing = false

  init(
    messenger: FlutterBinaryMessenger,
    parentViewController: UIViewController?
  ) {
    channel = FlutterMethodChannel(
      name: "buzz/native_emoji_picker",
      binaryMessenger: messenger
    )
    self.parentViewController = parentViewController
    super.init()
    Self.activeCoordinator = self
    channel.setMethodCallHandler { [weak self] call, result in
      self?.handle(call, result: result)
    }
  }

  @MainActor private static var nextMediaRequestID = 0

  /// [url]'s encoded bytes from Flutter. Cancelling the task cancels the
  /// download when no other surface needs it.
  @MainActor
  static func mediaBytes(for url: URL) async throws -> Data {
    guard let channel = activeCoordinator?.channel else {
      throw NativeEmojiMediaBytesError()
    }
    return try await NativeMediaBytes.load(url.absoluteString, over: channel)
  }

  @MainActor
  static func searchGifs(_ query: String) async throws -> [[String: String]] {
    guard let channel = activeCoordinator?.channel else { throw NativeEmojiMediaBytesError() }
    nextMediaRequestID += 1
    let id = nextMediaRequestID
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        channel.invokeMethod("gifSearch", arguments: ["id": id, "query": query]) { result in
          if let rows = result as? [[String: String]] { continuation.resume(returning: rows) }
          else { continuation.resume(throwing: NativeEmojiMediaBytesError()) }
        }
      }
    } onCancel: {
      Task { @MainActor in channel.invokeMethod("cancelGifSearch", arguments: id) }
    }
  }

  @MainActor
  static func stageGif(_ slug: String) async -> Bool {
    guard let channel = activeCoordinator?.channel else { return false }
    return await withCheckedContinuation { continuation in
      channel.invokeMethod("selectGif", arguments: slug) { continuation.resume(returning: $0 as? Bool == true) }
    }
  }

  private func handle(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard call.method == "present" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard let arguments = call.arguments as? [String: Any] else {
      result(
        FlutterError(
          code: "invalid_arguments",
          message: "Expected emoji-picker configuration.",
          details: nil
        )
      )
      return
    }

    DispatchQueue.main.async { [weak self] in
      result(self?.present(arguments: arguments) ?? false)
    }
  }

  @MainActor
  private func present(arguments: [String: Any]) -> Bool {
    // A sheet is already owned by an earlier caller; report busy rather than a
    // successful presentation so the caller does not treat this as its own.
    guard presentedController == nil else { return false }
    guard
      let data = NativeEmojiPickerDataLoader.load(arguments: arguments),
      let presenter = topViewController(
        from: parentViewController ?? activeWindowRootViewController()
      )
    else {
      return false
    }

    didNotifyDismissal = false
    isDismissing = false
    let appearance = NativeEmojiPickerAppearance(arguments: arguments)
    let content = NativeEmojiPickerView(
      data: data,
      appearance: appearance,
      showGifs: arguments["showGifs"] as? Bool ?? false,
      largeEmoji: arguments["largeEmoji"] as? Bool ?? false,
      initialSkinTone: (arguments["skinTone"] as? NSNumber)?.intValue ?? 0,
      onSelect: { [weak self] emoji in self?.select(emoji) },
      onSkinToneChanged: { [weak self] value in
        self?.channel.invokeMethod("skinToneChanged", arguments: value)
      },
      onClose: { [weak self] in self?.dismiss() }
    )
    let controller = UIHostingController(rootView: content)
    controller.view.backgroundColor = appearance.surface
    // A full-width bottom sheet stretches the grid across an iPad; a regular
    // width window gets a centered card sized like the phone sheet instead.
    let regularWidth = presenter.traitCollection.horizontalSizeClass == .regular
      && presenter.traitCollection.userInterfaceIdiom != .phone
    controller.modalPresentationStyle = regularWidth ? .formSheet : .pageSheet
    controller.overrideUserInterfaceStyle = appearance.isDark ? .dark : .light

    if regularWidth {
      controller.preferredContentSize = CGSize(
        width: 420,
        height: min(560, max(320, presenter.view.bounds.height - 96))
      )
      controller.sheetPresentationController?.prefersGrabberVisible = false
    } else if let sheet = controller.sheetPresentationController {
      let compactID = UISheetPresentationController.Detent.Identifier(
        "buzz.emoji.compact"
      )
      let mediumID = UISheetPresentationController.Detent.Identifier(
        "buzz.emoji.medium"
      )
      sheet.detents = [
        .custom(identifier: compactID) { context in
          context.maximumDetentValue * 0.34
        },
        .custom(identifier: mediumID) { context in
          context.maximumDetentValue * 0.67
        },
        .large(),
      ]
      sheet.selectedDetentIdentifier = mediumID
      sheet.prefersGrabberVisible = true
      sheet.prefersScrollingExpandsWhenScrolledToEdge = false
      sheet.prefersEdgeAttachedInCompactHeight = false
      sheet.widthFollowsPreferredContentSizeWhenEdgeAttached = true
    }

    presentedController = controller
    presenter.present(controller, animated: true) { [weak self, weak controller] in
      controller?.presentationController?.delegate = self
    }
    return true
  }

  @MainActor
  private func select(_ emoji: String) {
    // A single presentation returns at most one selection. The sheet stays
    // live through its dismissal animation, so ignore extra taps that arrive
    // before dismissal completes to avoid emitting duplicate selections.
    guard !isDismissing else { return }
    channel.invokeMethod("selected", arguments: emoji)
    dismiss()
  }

  @MainActor
  private func dismiss() {
    isDismissing = true
    guard let controller = presentedController else {
      notifyDismissalIfNeeded()
      return
    }
    controller.dismiss(animated: true) { [weak self] in
      self?.notifyDismissalIfNeeded()
    }
  }

  func presentationControllerDidDismiss(
    _ presentationController: UIPresentationController
  ) {
    notifyDismissalIfNeeded()
  }

  @MainActor
  private func notifyDismissalIfNeeded() {
    guard !didNotifyDismissal else { return }
    didNotifyDismissal = true
    presentedController = nil
    channel.invokeMethod("dismissed", arguments: nil)
  }

  @MainActor
  private func activeWindowRootViewController() -> UIViewController? {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }
      .flatMap(\.windows)
      .first(where: \.isKeyWindow)?
      .rootViewController
  }

  @MainActor
  private func topViewController(
    from viewController: UIViewController?
  ) -> UIViewController? {
    if let presented = viewController?.presentedViewController {
      return topViewController(from: presented)
    }
    if let navigation = viewController as? UINavigationController {
      return topViewController(from: navigation.visibleViewController)
    }
    if let tab = viewController as? UITabBarController {
      return topViewController(from: tab.selectedViewController)
    }
    return viewController
  }
}
