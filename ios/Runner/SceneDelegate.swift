import Flutter
import UIKit
import app_links

class SceneDelegate: FlutterSceneDelegate {
  override func scene(
    _ scene: UIScene,
    willConnectTo session: UISceneSession,
    options connectionOptions: UIScene.ConnectionOptions
  ) {
    guard let windowScene = scene as? UIWindowScene,
      let appDelegate = UIApplication.shared.delegate as? AppDelegate
    else {
      preconditionFailure("Buzz expects one window scene and its AppDelegate.")
    }
    let window = UIWindow(windowScene: windowScene)
    let root = BuzzRootController(surface: appDelegate.makeFlutterViewController())
    window.rootViewController = root
    self.window = window
    window.makeKeyAndVisible()

    super.scene(scene, willConnectTo: session, options: connectionOptions)

    // app_links 6 uses UIApplicationDelegate callbacks. With UIScene, launch
    // URLs arrive here instead; warm links still use Flutter's forwarding.
    // Save the launch URL in the plugin before Dart subscribes to its stream.
    if let url = connectionOptions.urlContexts.first?.url {
      // A quick action link is for this bridge, not Dart.
      if !HomeScreenShortcuts.shared.open(url) {
        AppLinks.shared.handleLink(url: url)
      }
    } else if let url = connectionOptions.userActivities
      .first(where: { $0.activityType == NSUserActivityTypeBrowsingWeb })?.webpageURL {
      AppLinks.shared.handleLink(url: url)
    }
    if let item = connectionOptions.shortcutItem {
      HomeScreenShortcuts.shared.handle(item)
    }
  }

  override func sceneDidDisconnect(_ scene: UIScene) {
    super.sceneDidDisconnect(scene)
    // iOS may connect a new scene later in this process. Like a scene that
    // made its own engine, this one's engine goes with it, and the next
    // scene, or background work that comes first, starts a fresh one.
    window = nil
    (UIApplication.shared.delegate as? AppDelegate)?.discardEngine()
  }

  override func scene(_ scene: UIScene, openURLContexts URLContexts: Set<UIOpenURLContext>) {
    let links = URLContexts.filter { !HomeScreenShortcuts.shared.open($0.url) }
    if !links.isEmpty {
      super.scene(scene, openURLContexts: links)
    }
  }

  override func windowScene(
    _ windowScene: UIWindowScene,
    performActionFor shortcutItem: UIApplicationShortcutItem,
    completionHandler: @escaping (Bool) -> Void
  ) {
    if HomeScreenShortcuts.shared.handle(shortcutItem) {
      completionHandler(true)
    } else {
      super.windowScene(windowScene, performActionFor: shortcutItem, completionHandler: completionHandler)
    }
  }
}

/// A stable presenter for the scene. The engine's view can move directly
/// between two visible containers without replacing the window's root.
final class BuzzRootController: UIViewController {
  let surface: BuzzFlutterViewController
  var presentingProfile = false
  override var shouldAutomaticallyForwardAppearanceMethods: Bool { !presentingProfile }
  override var childForStatusBarHidden: UIViewController? { surface }
  override var childForStatusBarStyle: UIViewController? { surface }

  init(surface: BuzzFlutterViewController) {
    self.surface = surface
    super.init(nibName: nil, bundle: nil)
  }
  required init?(coder: NSCoder) { fatalError() }

  override func viewDidLoad() {
    super.viewDidLoad()
    attachSurface(to: self)
  }

  func attachSurface(to destination: UIViewController, below cover: UIView? = nil) {
    guard surface.parent !== destination else { return }
    if surface.parent != nil {
      surface.willMove(toParent: nil)
      surface.view.removeFromSuperview()
      surface.removeFromParent()
    }
    destination.addChild(surface)
    if let cover {
      destination.view.insertSubview(surface.view, belowSubview: cover)
    } else {
      destination.view.addSubview(surface.view)
    }
    surface.view.frame = destination.view.bounds
    surface.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
    surface.didMove(toParent: destination)
    destination.view.setNeedsLayout()
  }
}

/// Owns scanner visibility without replacing Flutter's normal status-bar policy.
class BuzzFlutterViewController: FlutterViewController {
  private var scannerHidesStatusBar = false

  override var prefersStatusBarHidden: Bool {
    scannerHidesStatusBar || super.prefersStatusBarHidden
  }

  override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
    UIAccessibility.isReduceMotionEnabled ? .none : .fade
  }

  func setScannerStatusBarHidden(_ hidden: Bool) {
    guard scannerHidesStatusBar != hidden else { return }
    scannerHidesStatusBar = hidden
    UIView.animate(
      withDuration: UIAccessibility.isReduceMotionEnabled ? 0 : 0.23,
      delay: 0,
      options: [.beginFromCurrentState, .curveEaseInOut]
    ) {
      self.setNeedsStatusBarAppearanceUpdate()
    }
  }
}
