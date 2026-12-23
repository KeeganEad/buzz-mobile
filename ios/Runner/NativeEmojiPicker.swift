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
  func interrupt(_ controller: UIViewController) {
    if controller === presentedController { notifyDismissalIfNeeded() }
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

// Flutter creates a platform view before drawing it. Only its attachment
// to the window identifies the composition that contains this marker.
private final class ProfileFrameMarker: UIView, FlutterPlatformView {
  var ready: (() -> Void)?
  func view() -> UIView { self }

  override func didMoveToWindow() {
    super.didMoveToWindow()
    guard window != nil, ready != nil else { return }
    let link = CADisplayLink(target: self, selector: #selector(displayed(_:)))
    link.add(to: .main, forMode: .common)
  }

  @objc private func displayed(_ link: CADisplayLink) {
    link.invalidate()
    guard window != nil else { return }
    ready?()
    ready = nil
  }
}

final class ProfileFrameFactory: NSObject, FlutterPlatformViewFactory {
  private let channel: FlutterMethodChannel
  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "buzz/profile_sheet", binaryMessenger: messenger)
  }

  func createArgsCodec() -> FlutterMessageCodec & NSObjectProtocol {
    FlutterStandardMessageCodec.sharedInstance()
  }

  func create(withFrame frame: CGRect, viewIdentifier viewId: Int64, arguments args: Any?) -> FlutterPlatformView {
    let marker = ProfileFrameMarker(frame: frame)
    marker.isUserInteractionEnabled = false
    marker.accessibilityElementsHidden = true
    marker.ready = { [channel] in channel.invokeMethod("frame", arguments: args) }
    return marker
  }
}

// Both the app and its native profile sheet use the same running Flutter surface.
@MainActor
final class ProfileSheetPresenter: NSObject, UISheetPresentationControllerDelegate {
  private static func avatarRect(_ value: Any?) -> CGRect? {
    guard let r = value as? [CGFloat], r.count == 4, r.allSatisfy({ $0.isFinite }),
          r[2] > 0, r[3] > 0 else { return nil }
    return CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
  }

  private let compact = UISheetPresentationController.Detent.Identifier("profile.header")
  private let channel: FlutterMethodChannel
  // UIKit uses the same scroll view for detent negotiation and list scrolling.
  // Keep the Flutter viewport at its expanded height while the sheet reveals it.
  private final class ProfileScrollView: UIScrollView {
    override func touchesShouldCancel(in view: UIView) -> Bool {
      // Flutter handles taps. Once the finger pans, UIKit owns the drag,
      // including when a second swipe begins over an embedded control.
      true
    }
  }
  private final class ProfileViewport: UIView {
    weak var scroll: UIScrollView?

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
      let hit = super.hitTest(point, with: event)
      guard hit != nil, let scroll, scroll.isScrollEnabled,
            point.y >= 0, point.y < 60 else { return hit }
      // The center of the fixed profile header is decorative. Make UIKit see
      // the profile scroll view here, rather than the navigation effect's
      // embedded scroll view. Keep both navigation action areas tappable.
      if point.x >= safeAreaInsets.left + 68 && point.x < bounds.width - safeAreaInsets.right - 68 {
        return scroll
      }
      return hit
    }
  }
  private final class ProfileHost: UIViewController, UIScrollViewDelegate, UIGestureRecognizerDelegate {
    // Only the current handoff may release the temporary window. A close
    // can start before the opening crossfade has finished.
    private var avatarWindow: UIWindow?
    func showAvatar(_ avatar: UIView, over window: UIWindow, scene: UIWindowScene) -> UIWindow {
      avatarWindow?.isHidden = true
      let overlay = UIWindow(windowScene: scene)
      overlay.frame = window.frame
      overlay.windowLevel = window.windowLevel + 1
      overlay.backgroundColor = .clear
      overlay.isUserInteractionEnabled = false
      overlay.addSubview(avatar)
      avatarWindow = overlay
      overlay.isHidden = false
      return overlay
    }

    func releaseAvatar(_ overlay: UIWindow) {
      guard avatarWindow === overlay else { return }
      overlay.isHidden = true
      avatarWindow = nil
    }

    var startReturn: (() -> Void)?
    override func viewWillDisappear(_ animated: Bool) {
      super.viewWillDisappear(animated)
      if let avatarWindow { releaseAvatar(avatarWindow) }
      // During a drag or a compact dismissal the portrait belongs to the sheet.
      guard animated, isBeingDismissed,
            sheetPresentationController?.selectedDetentIdentifier == .large,
            transitionCoordinator?.initiallyInteractive == false else { return }
      startReturn?()
    }

    var rosterRect = CGRect.zero
    private let rosterPan = UIPanGestureRecognizer()
    private var coordinatedPans = Set<ObjectIdentifier>()

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
      let point = touch.location(in: surface.view)
      return scroll.isScrollEnabled && point.y >= 60 &&
        rosterRect.contains(CGPoint(x: point.x, y: point.y + scroll.contentOffset.y))
    }

    let scroll = ProfileScrollView()
    let surface: FlutterViewController
    let onScroll: (CGFloat) -> Void
    weak var root: BuzzRootController?
    var reportHeight: ((CGFloat) -> Void)?
    var layoutRail: ((UIWindow) -> Void)?
    var fitsVisibleSheet = false
    var documentHeight: CGFloat = 340
    override var shouldAutomaticallyForwardAppearanceMethods: Bool { false }
    init(surface: FlutterViewController, onScroll: @escaping (CGFloat) -> Void) {
      self.surface = surface
      self.onScroll = onScroll
      super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError() }
    override func loadView() {
      let viewport = ProfileViewport()
      viewport.scroll = scroll
      view = viewport
      scroll.frame = view.bounds
      scroll.autoresizingMask = [.flexibleWidth, .flexibleHeight]
      view.addSubview(scroll)
      scroll.contentInsetAdjustmentBehavior = .never
      scroll.delaysContentTouches = false
      scroll.alwaysBounceVertical = true
      scroll.showsVerticalScrollIndicator = false
      scroll.delegate = self
      // The embedded navigation backdrop has its own scroll view. Register the
      // profile viewport explicitly for UIKit’s sheet expansion gesture.
      setContentScrollView(scroll)
      view.addGestureRecognizer(scroll.panGestureRecognizer)
      rosterPan.delegate = self
      rosterPan.cancelsTouchesInView = false
      rosterPan.delaysTouchesEnded = false
      view.addGestureRecognizer(rosterPan)
      scroll.panGestureRecognizer.require(toFail: rosterPan)
    }
    override func viewIsAppearing(_ animated: Bool) {
      super.viewIsAppearing(animated)
      root?.attachSurface(to: self)
    }
    override func viewDidLayoutSubviews() {
      super.viewDidLayoutSubviews()
      // Let Flutter receive the entire drag when it begins in the roster.
      var ancestor = view.superview
      while let current = ancestor {
        for case let pan as UIPanGestureRecognizer in current.gestureRecognizers ?? [] {
          if coordinatedPans.insert(ObjectIdentifier(pan)).inserted { pan.require(toFail: rosterPan) }
        }
        if current === presentationController?.containerView { break }
        ancestor = current.superview
      }
      let size = scroll.bounds.size
      if view.window != nil { reportHeight?(size.height) }
      guard surface.parent === self, let window = view.window else { return }
      layoutRail?(window)
      // A minimized call pins its controls below the navigator. Give that shell
      // the visible height so those controls stay inside the compact detent.
      let height = (fitsVisibleSheet || modalPresentationStyle == .formSheet) ? size.height : max(window.bounds.height - window.safeAreaInsets.top, size.height)
      let content = CGSize(width: size.width, height: max(height, documentHeight))
      if scroll.contentSize != content { scroll.contentSize = content }
      surface.view.frame = CGRect(x: 0, y: 0, width: size.width, height: height)
    }
    func scrollViewDidScroll(_ scrollView: UIScrollView) {
      onScroll(scrollView.contentOffset.y)
    }
  }
  private final class Session {
    let id: Int
    let source: BuzzRootController
    let backdrop: UIView
    let surface: FlutterViewController
    let host: ProfileHost
    var avatarReturnInvalidated = false
    var avatarSnapshot: UIView?
    var avatarCover: UIView?
    var railClose: UIView?
    var inRail: Bool?
    var ordinaryDetents: [UISheetPresentationController.Detent] = []
    var maximumHeight: CGFloat = 0
    var lastVisibility: CGFloat?
    var height: CGFloat = 340
    init(id: Int, source: BuzzRootController, backdrop: UIView, surface: FlutterViewController, host: ProfileHost) {
      self.host = host
      self.id = id
      self.source = source
      self.backdrop = backdrop
      self.surface = surface
    }
  }
  var interruptOverlays: ((UIViewController) -> Void)?
  private var sessions = [Session]()
  init(messenger: FlutterBinaryMessenger) {
    channel = FlutterMethodChannel(name: "buzz/profile_sheet", binaryMessenger: messenger)
    super.init()
    channel.setMethodCallHandler { [weak self] call, result in
      guard let self, let args = call.arguments as? [String: Any], let id = args["id"] as? Int else { result(false); return }
      switch call.method {
      case "prepare":
        let window = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
          .flatMap(\.windows).first(where: \.isKeyWindow)
        guard self.sessions.isEmpty, let window, let source = window.rootViewController as? BuzzRootController,
              source.presentedViewController == nil,
              source.surface.engine.viewController === source.surface,
              let backdrop = source.view.snapshotView(afterScreenUpdates: false) else { result(false); return }
        backdrop.frame = source.view.bounds
        backdrop.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        backdrop.isUserInteractionEnabled = true
        source.presentingProfile = true
        source.view.addSubview(backdrop)
        let surface = source.surface
        let host = ProfileHost(surface: surface) { [weak self] offset in
          self?.channel.invokeMethod("scroll", arguments: ["id": id, "offset": offset])
        }
        host.root = source
        let centered = args["centered"] as? Bool == true
        host.modalPresentationStyle = centered ? .formSheet : .pageSheet
        if centered {
          host.preferredContentSize = CGSize(width: 540, height: max(320, window.bounds.height - 48))
          #if canImport(UIKit, _version: 9127.0.85)
          if #available(iOS 27.0, *) { host.sheetPresentationController?.preferredPlacement = .center }
          #endif
        }
        let session = Session(id: id, source: source, backdrop: backdrop, surface: surface, host: host)
        // Capture before the shared Flutter surface switches to the profile.
        if !UIAccessibility.isReduceMotionEnabled,
           let origin = Self.avatarRect(args["avatarOrigin"]),
           surface.view.bounds.contains(origin),
           let bytes = args["avatarImage"] as? FlutterStandardTypedData,
           let image = UIImage(data: bytes.data) {
          let snapshot = UIImageView(image: image)
          snapshot.frame = surface.view.convert(origin, to: window)
          snapshot.isUserInteractionEnabled = false
          session.avatarSnapshot = snapshot
          if let background = args["avatarBackground"] as? NSNumber {
            let cover = UIView(frame: surface.view.convert(origin, to: backdrop))
            cover.backgroundColor = UIColor(argb: background.uint32Value)
            session.avatarCover = cover
          }
        }
        host.reportHeight = { [weak self, weak session] height in
          guard let session, session.maximumHeight > session.height else { return }
          let visibility = min(1, max(0, (session.maximumHeight - height) /
            (session.maximumHeight - session.height)))
          guard session.lastVisibility != visibility else { return }
          session.lastVisibility = visibility
          self?.channel.invokeMethod("compactVisibility", arguments: ["id": id, "value": visibility])
        }
        if args["allowRailClose"] as? Bool == true {
          // The compact sheet starts below the rail slot. Keep the control
          // in the presentation container as the sheet changes detents.
          let (glass, stack) = NavigationControlCapsule.make(
            controlSize: 48, fallbackBackground: .secondarySystemBackground)
          let button = UIButton(type: .system)
          button.setImage(UIImage(systemName: "xmark"), for: .normal)
          button.tintColor = .label
          button.accessibilityLabel = "Close profile"
          button.addAction(UIAction { [weak self] _ in
            self?.channel.invokeMethod("railClose", arguments: ["id": id])
          }, for: .touchUpInside)
          stack.addArrangedSubview(button)
          session.railClose = glass
          host.layoutRail = { [weak session, weak self] window in
            guard let session, let close = session.railClose else { return }
            var anchor: CGPoint?
            #if canImport(UIKit, _version: 9127.0.85)
            if #available(iOS 27.1, *), min(window.bounds.width, window.bounds.height) < 600,
               let rail = window.buzzRailGeometry {
              anchor = CGPoint(x: rail.center, y: rail.top.map { $0 + 12 } ?? 170)
            }
            #endif
            if let anchor {
              let origin = close.superview?.convert(anchor, from: window) ?? anchor
              close.frame = CGRect(x: origin.x - 24, y: origin.y, width: 48, height: 48)
            }
            let inRail = anchor != nil
            close.isHidden = !inRail || !session.host.scroll.isScrollEnabled
            if session.inRail != inRail {
              session.inRail = inRail
              self?.channel.invokeMethod("railOwnership", arguments: ["id": id, "inRail": inRail])
            }
          }
          host.layoutRail?(window)
        }
        self.sessions.append(session)
        if let sheet = host.sheetPresentationController {
          sheet.detents = centered ? [.large()] : [.custom(identifier: self.compact) { [weak session] context in
            let bottom = session?.source.view.safeAreaInsets.bottom ?? 0
            session?.maximumHeight = context.maximumDetentValue + bottom
            return min(context.maximumDetentValue, max(1, (session?.height ?? 340) - bottom))
          }, .large()]
          session.ordinaryDetents = sheet.detents
          sheet.selectedDetentIdentifier = args["expanded"] as? Bool == true ? .large : self.compact
          sheet.prefersGrabberVisible = true
          sheet.prefersScrollingExpandsWhenScrolledToEdge = true
          sheet.delegate = self
        }
        result("buzz/profile_frame")
      case "invalidateAvatarReturn":
        if let s = self.sessions.last, s.id == id {
          s.avatarReturnInvalidated = true
          s.host.startReturn = nil
        }
        result(nil)
      case "present":
        guard let s = self.sessions.last, s.id == id else { result(false); return }
        guard s.source.viewIfLoaded?.window != nil,
              s.source.presentedViewController == nil,
              !s.source.isBeingDismissed else { result(false); return }
        s.source.present(s.host, animated: !UIAccessibility.isReduceMotionEnabled) {
          if let close = s.railClose, !s.host.isBeingDismissed {
            s.host.presentationController?.containerView?.addSubview(close)
            if let window = close.window { s.host.layoutRail?(window) }
          }
        }
        let accepted = s.host.presentingViewController != nil
        defer { s.avatarSnapshot = nil }
        guard accepted, let avatar = s.avatarSnapshot,
              let destination = Self.avatarRect(args["avatarDestination"]),
              let coordinator = s.host.transitionCoordinator,
              let window = s.source.view.window, let scene = window.windowScene,
              !UIAccessibility.isReduceMotionEnabled else { result(accepted); return }
        let origin = avatar.frame
        let initialSize = window.bounds.size
        let overlay = s.host.showAvatar(avatar, over: window, scene: scene)
        // Hide the original in the frozen details page until the sheet covers it.
        let cover = s.avatarCover
        if let cover { s.backdrop.addSubview(cover) }
        // Keep the sheet's system animation. Only the portrait travels between
        // the two Flutter layouts, in the transition container's coordinates.
        var completed = false
        func finishFlight() {
          guard !completed else { return }
          completed = true
          cover?.removeFromSuperview()
          // Flutter still hides the portrait here. Keep only the background
          // behind it to cover the live portrait while the sheet slides away.
          if !s.avatarReturnInvalidated, let image = (avatar as? UIImageView)?.image,
             let patch = s.surface.view.resizableSnapshotView(
               from: destination, afterScreenUpdates: false, withCapInsets: .zero
             ) {
            s.host.startReturn = { [weak s] in
              guard let s, let coordinator = s.host.transitionCoordinator,
                    let window = s.host.view.window, window.bounds.size == initialSize,
                    !UIAccessibility.isReduceMotionEnabled,
                    abs(s.host.scroll.contentOffset.y) < 1 else { return }
              let returning = UIImageView(image: image)
              returning.frame = s.host.view.convert(destination, to: window)
              // The sheet is already onscreen. Share its window so the portrait
              // and its mask reach the compositor in the same transaction.
              returning.isUserInteractionEnabled = false
              window.addSubview(returning)
              patch.frame = destination
              patch.isUserInteractionEnabled = false
              func cleanup() {
                returning.removeFromSuperview()
                cover?.removeFromSuperview()
                patch.removeFromSuperview()
              }
              if !coordinator.animate(alongsideTransition: { _ in
                UIView.performWithoutAnimation {
                  window.bringSubviewToFront(returning)
                  s.host.view.addSubview(patch)
                  if let cover { s.backdrop.addSubview(cover) }
                }
                returning.frame = origin
              }, completion: { _ in cleanup() }) { cleanup() }
            }
          }
          result(true)
          UIView.animate(withDuration: 0.1, animations: { avatar.alpha = 0 }) { _ in
            s.host.releaseAvatar(overlay)
          }
        }
        let scheduled = coordinator.animate(alongsideTransition: { _ in
          let frame = s.host.presentationController?.frameOfPresentedViewInContainerView ?? s.host.view.frame
          avatar.frame = destination.offsetBy(dx: frame.minX, dy: frame.minY)
        }, completion: { _ in finishFlight() })
        if !scheduled { finishFlight() }
      case "photo":
        if let s = self.sessions.last, s.id == id, let sheet = s.host.sheetPresentationController,
           let open = args["open"] as? Bool {
          s.host.isModalInPresentation = open
          let updateDetents = {
            sheet.detents = open ? [.large()] : s.ordinaryDetents
            sheet.selectedDetentIdentifier = .large
          }
          if UIAccessibility.isReduceMotionEnabled {
            updateDetents()
          } else {
            sheet.animateChanges(updateDetents)
          }
          self.channel.invokeMethod("expanded", arguments: ["id": id, "expanded": true])
        }
        result(nil)
      case "resetScroll":
        if let s = self.sessions.last, s.id == id {
          s.host.scroll.setContentOffset(.zero, animated: false)
        }
        result(nil)
      case "expand":
        if let s = self.sessions.last, s.id == id, let sheet = s.host.sheetPresentationController,
           sheet.selectedDetentIdentifier != .large {
          self.selectDetent(.large, in: sheet)
        }
        result(nil)
      case "height":
        if let s = self.sessions.last, s.id == id, let h = args["height"] as? Double {
          if let document = args["document"] as? Double {
            if let r = args["roster"] as? [CGFloat], r.count == 4 {
              s.host.rosterRect = CGRect(x: r[0], y: r[1], width: r[2], height: r[3])
            } else {
              s.host.rosterRect = .zero
            }
            s.host.fitsVisibleSheet = args["fitsVisibleSheet"] as? Bool == true
            s.host.documentHeight = document
            let active = args["active"] as? Bool ?? true
            s.railClose?.isHidden = !active || s.inRail != true
            if s.host.scroll.isScrollEnabled != active { s.host.scroll.isScrollEnabled = active }
            s.host.view.setNeedsLayout()
          }
          s.host.sheetPresentationController?.prefersGrabberVisible = args["showGrabber"] as? Bool ?? true
          guard s.height != h else { result(nil); return }
          s.height = h
          s.host.sheetPresentationController?.invalidateDetents()
        }
        result(nil)
      case "dismiss":
        guard let s = self.sessions.last, s.id == id else { result(nil); return }
        s.railClose?.removeFromSuperview()
        s.railClose = nil
        if s.host.presentingViewController == nil {
          self.restoreSurface(s)
          result(true)
        } else {
          if let snapshot = s.surface.view.snapshotView(afterScreenUpdates: false) {
            s.host.view.addSubview(snapshot)
          }
          self.interruptOverlays?(s.host)
          self.restoreSurface(s)
          s.source.dismiss(animated: !UIAccessibility.isReduceMotionEnabled) { result(true) }
        }
      case "reveal":
        if let s = self.sessions.last, s.id == id {
          self.sessions.removeLast()
          s.backdrop.removeFromSuperview()
          s.source.presentingProfile = false
        }
        result(nil)
      default: result(FlutterMethodNotImplemented)
      }
    }
  }

  private func selectDetent(_ id: UISheetPresentationController.Detent.Identifier,
                            in sheet: UISheetPresentationController) {
    if UIAccessibility.isReduceMotionEnabled {
      sheet.selectedDetentIdentifier = id
    } else {
      sheet.animateChanges { sheet.selectedDetentIdentifier = id }
    }
  }

  private func restoreSurface(_ session: Session) {
    session.source.attachSurface(to: session.source, below: session.backdrop)
  }
  func presentationControllerDidDismiss(_ controller: UIPresentationController) {
    guard let s = sessions.last, controller.presentedViewController === s.host else { return }
    // Keep the chat snapshot covering Flutter until Dart removes the profile
    // route and submits a full-window frame.
    channel.invokeMethod("dismissed", arguments: ["id": s.id])
  }
  func sheetPresentationControllerDidChangeSelectedDetentIdentifier(_ sheet: UISheetPresentationController) {
    guard let s = sessions.last, sheet.presentedViewController === s.host else { return }
    channel.invokeMethod("expanded", arguments: ["id": s.id, "expanded": sheet.selectedDetentIdentifier == .large])
  }
}
