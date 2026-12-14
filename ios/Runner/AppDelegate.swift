import AuthenticationServices
import AVFoundation
import BuzzPushKit
import DeclaredAgeRange
import Flutter
import UIKit
import UserNotifications
import os.log

@main
@objc class AppDelegate: FlutterAppDelegate {
  /// The app's one root Flutter engine. It starts when the process launches, so
  /// Dart runs even when iOS launches the app with no scene, for example to
  /// deliver a notification action. The scene's view controller attaches to it.
  /// It stops when that scene disconnects, and `ensureEngine()` starts a new
  /// one for the next scene or for background work that arrives first.
  private var flutterEngine: FlutterEngine?
  private var nativeMessagePresentationCoordinator: NativeMessagePresentationCoordinator?
  private var mediaUploadChannel: FlutterMethodChannel?
  private var pushChannel: FlutterMethodChannel?
  private let apnsRegistrationBuffer = APNsRegistrationBuffer()
  private let pushNavigationBuffer = BuzzPushNavigationBuffer()
  private let homeVoiceNotifications = OSAllocatedUnfairLock(
    initialState: [String: BuzzHomeVoiceNotification]()
  )
  private var apnsDeviceToken: Data?
  private lazy var endpointGrantStore = BuzzPushEndpointGrantKeychainStore(
    accessGroup: Bundle.main.object(forInfoDictionaryKey: "BuzzKeychainAccessGroup") as? String
  )
  private var enrollmentTask: Task<Void, Never>?
  private lazy var notificationReplyBridge = BuzzNotificationReplyBridge(
    appGroupIdentifier: appGroupIdentifier)
  var appGroupIdentifier: String? {
    Bundle.main.object(forInfoDictionaryKey: "BuzzAppGroupIdentifier") as? String
  }
  private var pushKeychainAccessGroup: String? {
    Bundle.main.object(forInfoDictionaryKey: "BuzzKeychainAccessGroup") as? String
  }
  private lazy var pushSnapshotBridge = BuzzPushSnapshotBridge(
    appGroupIdentifier: appGroupIdentifier,
    endpointGrantStore: endpointGrantStore,
    keychainAccessGroup: pushKeychainAccessGroup
  )
  private var communityKeyboardChannel: FlutterMethodChannel?
  private var communityKeyboardObserver: NSObjectProtocol?
  private var hapticsChannel: FlutterMethodChannel?
  private let voiceStartFeedback = UIImpactFeedbackGenerator(style: .medium)
  private let voiceCancelFeedback = UIImpactFeedbackGenerator(style: .rigid)
  private var appGroupChannel: FlutterMethodChannel?
  private var diagnosticsChannel: FlutterMethodChannel?
  private var privateStorageChannel: FlutterMethodChannel?
  private var shareSuggestions: ShareSuggestions?
  private var qrScannerChannel: FlutterMethodChannel?
  private var ageSignalChannel: FlutterMethodChannel?
  var requestPlatformAgeSignal: @MainActor (UIViewController) async throws -> [String: Any] =
    AppDelegate.platformAgeSignal
  private var ageSignalTask: Task<Void, Never>?
  private var ageSignalRequestID: UUID?
  private var ageSignalResult: FlutterResult?
  private var concentricSheetSurfaceChannel: FlutterMethodChannel?
  private var conversationMenu: ConversationMenu?
  private var nativePhotoZoomCoordinator: NativePhotoZoomCoordinator?
  private var nativeAttachmentPopoverCoordinator: NativeAttachmentPopoverCoordinator?
  private var nativeEmojiPickerCoordinator: NativeEmojiPickerCoordinator?
  private var nativeCreateChannelSheetCoordinator: NativeCreateChannelSheetCoordinator?
  private var nativeChannelActionsSheetCoordinator: NativeChannelActionsSheetCoordinator?
  private var nativeAddMembersSheetCoordinator: NativeAddMembersSheetCoordinator?
  private var nativeConfirmationDialogCoordinator: NativeConfirmationDialogCoordinator?
  private var nativeProfileSetupCoordinator: NativeProfileSetupCoordinator?
  private var nativeCommunityEntryCoordinator: NativeCommunityEntryCoordinator?
  private var nativeProfileTextEditorCoordinator: NativeProfileTextEditorCoordinator?
  private var identityFilePlugin: IdentityFilePlugin?
  private var photoLibrarySaver: PhotoLibrarySaver?
  private var hostedHpkeChannel: FlutterMethodChannel?
  private var browserAuthBridge: BuzzBrowserAuthBridge?
  private var deviceTranscriptionPlugin: DeviceTranscriptionPlugin?
  private var homeSpeech: HomeSpeech?
  private var huddleMediaPlugin: HuddleMediaPlugin?

  override func application(
    _ application: UIApplication,
    didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?
  ) -> Bool {
    // Age checking and notification restoration run asynchronously from
    // Flutter. No age-related storage or platform request may delay launch.
    UNUserNotificationCenter.current().delegate = self
    BuzzNotificationReplyBridge.registerCategory()
    QuickSendBridge.shared.startEngine = { [weak self] in self?.ensureEngine() }
    // The engine and its plugins come before super, which forwards the launch
    // to the plugins registered so far.
    ensureEngine()
    return super.application(application, didFinishLaunchingWithOptions: launchOptions)
  }

  /// The running engine, started first if none is: at launch, when a scene
  /// connects after the last one's engine stopped, and for work that arrives
  /// with no scene in between, such as a notification action.
  @discardableResult
  func ensureEngine() -> FlutterEngine {
    if let flutterEngine { return flutterEngine }
    let engine = FlutterEngine(name: "buzz")
    let started = engine.run()
    precondition(started, "The Flutter engine failed to start.")
    flutterEngine = engine
    configure(engine)
    return engine
  }

  /// Stops the engine when its scene disconnects, as the scene's own engine
  /// stopped before the app started one at launch. Dart work still running
  /// ends with it. A pending age check and quick send calls fail now, held
  /// notification replies end at their deadline, and updates for Dart wait
  /// for the next engine.
  func discardEngine() {
    guard let engine = flutterEngine else { return }
    cancelAgeSignalRequest()
    apnsRegistrationBuffer.detach()
    QuickSendBridge.shared.detach()
    HomeScreenShortcuts.shared.detach()
    if let observer = communityKeyboardObserver {
      NotificationCenter.default.removeObserver(observer)
    }
    communityKeyboardObserver = nil
    detachCoordinators()
    nativeProfileSetupCoordinator = nil
    nativeCommunityEntryCoordinator = nil
    conversationMenu = nil
    identityFilePlugin = nil
    photoLibrarySaver = nil
    shareSuggestions = nil
    browserAuthBridge = nil
    deviceTranscriptionPlugin = nil
    huddleMediaPlugin = nil
    communityKeyboardChannel = nil
    hostedHpkeChannel = nil
    mediaUploadChannel = nil
    pushChannel = nil
    appGroupChannel = nil
    diagnosticsChannel = nil
    privateStorageChannel = nil
    hapticsChannel = nil
    qrScannerChannel = nil
    ageSignalChannel = nil
    concentricSheetSurfaceChannel = nil
    flutterEngine = nil
    engine.destroyContext()
  }

  /// The scene's root view controller, showing the app's engine, which starts
  /// first if the last scene's engine stopped. Call it once for each scene
  /// that connects; nothing else may create a view controller for this
  /// engine, or a second engine would run the app again.
  func makeFlutterViewController() -> BuzzFlutterViewController {
    let engine = ensureEngine()
    let controller = BuzzFlutterViewController(engine: engine, nibName: nil, bundle: nil)
    // A controller made with an engine shows black until the first frame;
    // the launch screen covers that gap, as the storyboard's controller did.
    _ = controller.loadDefaultSplashScreenView()
    attachCoordinators(to: controller, messenger: engine.binaryMessenger)
    return controller
  }

  /// Everything that needs no view controller, so it works with none, as in a
  /// launch without a scene. What presents UI on the view controller is in
  /// `attachCoordinators(to:messenger:)`.
  private func configure(_ engine: FlutterEngine) {
    GeneratedPluginRegistrant.register(with: engine)
    if let registrar = engine.registrar(forPlugin: "BuzzAvatarVideo") {
      let caches = appGroupIdentifier.flatMap {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
      }?.appendingPathComponent("Library/Caches", isDirectory: true)
      registrar.register(
        AvatarVideoFactory(messenger: registrar.messenger(), cachesDirectory: caches),
        withId: "buzz/avatar-video")
    }
    engine.registrar(forPlugin: "BuzzToastLayer")?.register(
      ToastLayerFactory(), withId: "buzz/toast_layer")
    if let registrar = engine.registrar(forPlugin: "ActiveDaysWheel") {
      registrar.register(ActiveDaysWheelFactory(messenger: registrar.messenger()), withId: "buzz/active_days_wheel")
    }
    if let registrar = engine.registrar(forPlugin: "BuzzIosMediaCarousel") {
      registrar.register(IosMediaCarouselFactory(messenger: registrar.messenger()), withId: "buzz/ios_media_carousel")
    }

    if let registrar = engine.registrar(forPlugin: "ConversationMenuRow") {
      conversationMenu = ConversationMenu(messenger: registrar.messenger()) { registrar.viewController }
    }
    let messenger = engine.binaryMessenger
    let keyboardChannel = FlutterMethodChannel(
      name: "buzz/community_keyboard", binaryMessenger: messenger)
    communityKeyboardChannel = keyboardChannel
    if let observer = communityKeyboardObserver {
      NotificationCenter.default.removeObserver(observer)
    }
    communityKeyboardObserver = NotificationCenter.default.addObserver(
      forName: UIResponder.keyboardWillShowNotification, object: nil, queue: .main
    ) { _ in
      // Deliver after UIKit finishes preparing the keyboard in this run-loop turn.
      DispatchQueue.main.async {
        keyboardChannel.invokeMethod("willShow", arguments: nil)
      }
    }
    identityFilePlugin = IdentityFilePlugin(messenger: messenger)
    photoLibrarySaver = PhotoLibrarySaver(messenger: messenger)
    HomeScreenShortcuts.shared.attach(messenger: messenger)
    shareSuggestions = ShareSuggestions { [weak self] in
      self?.appGroupIdentifier.flatMap {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
      }
    }
    shareSuggestions?.attach(messenger: messenger)
    QuickSendBridge.shared.attach(messenger: messenger)
    browserAuthBridge = BuzzBrowserAuthBridge(messenger: messenger)
    hostedHpkeChannel = FlutterMethodChannel(name: "buzz/hosted_hpke", binaryMessenger: messenger)
    hostedHpkeChannel?.setMethodCallHandler { call, result in
      guard call.method == "seal" else { result(FlutterMethodNotImplemented); return }
      guard let args = call.arguments as? [String: Any],
        let recipient = args["recipient"] as? FlutterStandardTypedData,
        let plaintext = args["plaintext"] as? FlutterStandardTypedData,
        let aad = args["aad"] as? FlutterStandardTypedData else {
        result(FlutterError(code: "invalid_input", message: nil, details: nil)); return
      }
      do {
        let sealed = try HostedHpkeBackup.seal(recipient: recipient.data, plaintext: plaintext.data, aad: aad.data)
        result(["enc": FlutterStandardTypedData(bytes: sealed.enc), "ciphertext": FlutterStandardTypedData(bytes: sealed.ciphertext)])
      } catch {
        result(FlutterError(code: "backup_unavailable", message: nil, details: nil))
      }
    }
    deviceTranscriptionPlugin = DeviceTranscriptionPlugin(messenger: messenger)
    homeSpeech = HomeSpeech(messenger: messenger)
    huddleMediaPlugin = HuddleMediaPlugin(messenger: messenger)
    if let registrar = engine.registrar(forPlugin: "BuzzIosNavigationBar") {
      registrar.register(IosNavigationBarFactory(messenger: messenger, parentProvider: { registrar.viewController }), withId: "buzz/ios_navigation_bar")
    }
    mediaUploadChannel = FlutterMethodChannel(
      name: "buzz/media_upload",
      binaryMessenger: messenger
    )
    mediaUploadChannel?.setMethodCallHandler { [weak self] call, result in
      self?.handleMediaUploadMethodCall(call, result: result)
    }
    pushChannel = FlutterMethodChannel(
      name: "buzz/push",
      binaryMessenger: messenger
    )
    pushChannel?.setMethodCallHandler { [weak self] call, result in
      self?.handlePushMethodCall(call, result: result)
    }
    apnsRegistrationBuffer.attach { [weak self] update in
      self?.pushChannel?.invokeMethod(update.method, arguments: update.arguments)
    }
    notificationReplyBridge.notifyFlutter = { [weak self] in
      self?.pushChannel?.invokeMethod("notificationReplyAvailable", arguments: nil)
    }
    appGroupChannel = FlutterMethodChannel(
      name: "buzz/app_group",
      binaryMessenger: messenger
    )
    appGroupChannel?.setMethodCallHandler { [weak self] call, result in
      let container = self?.appGroupIdentifier.flatMap {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: $0)
      }
      switch call.method {
      case "cachesDirectory":
        // Caches the app's extensions can read too. The OS may purge it.
        result(container?.appendingPathComponent("Library/Caches", isDirectory: true).path)
      case "pendingSharesDirectory":
        // Where the share extension leaves items for the app to pick up.
        result(container?.appendingPathComponent("PendingShares", isDirectory: true).path)
      default:
        result(FlutterMethodNotImplemented)
      }
    }
    diagnosticsChannel = FlutterMethodChannel(
      name: "buzz/diagnostics",
      binaryMessenger: messenger
    )
    diagnosticsChannel?.setMethodCallHandler { call, result in
      guard call.method == "installIdDirectory" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(Self.backupExcludedSupportDirectory("Diagnostics"))
    }
    privateStorageChannel = FlutterMethodChannel(
      name: "buzz/private_storage", binaryMessenger: messenger
    )
    privateStorageChannel?.setMethodCallHandler { call, result in
      guard call.method == "messageOutboxDirectory" else {
        result(FlutterMethodNotImplemented)
        return
      }
      result(Self.backupExcludedSupportDirectory("message-outbox"))
    }
    hapticsChannel = FlutterMethodChannel(
      name: "buzz/haptics",
      binaryMessenger: messenger
    )
    hapticsChannel?.setMethodCallHandler { [weak self] call, result in
      guard let self else {
        result(FlutterMethodNotImplemented)
        return
      }
      switch call.method {
      case "voicePrepareStart":
        self.voiceStartFeedback.prepare()
      case "voicePrepareCancel":
        self.voiceCancelFeedback.prepare()
      case "voiceStart":
        self.voiceStartFeedback.impactOccurred(intensity: 1)
        self.voiceCancelFeedback.prepare()
      case "voiceCancel":
        self.voiceCancelFeedback.impactOccurred(intensity: 1)
        self.voiceCancelFeedback.prepare()
      case "success", "error":
        let generator = UINotificationFeedbackGenerator()
        generator.prepare()
        generator.notificationOccurred(call.method == "error" ? .error : .success)
      default:
        result(FlutterMethodNotImplemented)
        return
      }
      result(nil)
    }
    qrScannerChannel = FlutterMethodChannel(
      name: "buzz/qr_scanner",
      binaryMessenger: messenger
    )
    qrScannerChannel?.setMethodCallHandler { call, result in
      Self.handleQrScannerMethodCall(call, result: result)
    }
    ageSignalChannel = FlutterMethodChannel(
      name: "buzz/age_signal",
      binaryMessenger: messenger
    )
    let ageSignalRegistrar = engine.registrar(
      forPlugin: "BuzzAgeSignal"
    )
    ageSignalChannel?.setMethodCallHandler { [weak self] call, result in
      self?.handleAgeSignalMethodCall(
        call,
        viewController: ageSignalRegistrar?.viewController,
        result: result
      )
    }

    if let inlinePhotoPickerRegistrar = engine.registrar(
      forPlugin: "BuzzInlinePhotoPicker"
    ) {
      inlinePhotoPickerRegistrar.register(
        InlinePhotoPickerFactory(
          messenger: messenger,
          parentViewController: { inlinePhotoPickerRegistrar.viewController }
        ),
        withId: "buzz/inline_photo_picker"
      )
    }

    if let concentricSheetRegistrar = engine.registrar(
      forPlugin: "BuzzConcentricSheetSurface"
    ) {
      concentricSheetRegistrar.register(
        ConcentricSheetSurfaceFactory(messenger: messenger),
        withId: "buzz/concentric_sheet_surface"
      )
      concentricSheetSurfaceChannel = FlutterMethodChannel(
        name: "buzz/concentric_sheet_surface",
        binaryMessenger: messenger
      )
      concentricSheetSurfaceChannel?.setMethodCallHandler { call, result in
        guard call.method == "isSupported" else {
          result(FlutterMethodNotImplemented)
          return
        }
        if #available(iOS 26.0, *) {
          result(true)
        } else {
          result(false)
        }
      }
    }

    if let jumpToLatestGlassRegistrar = engine.registrar(
      forPlugin: "BuzzJumpToLatestGlassButton"
    ) {
      jumpToLatestGlassRegistrar.register(
        JumpToLatestGlassButtonFactory(messenger: messenger),
        withId: "buzz/jump_to_latest_glass"
      )
    }

    if let navigationGlassRegistrar = engine.registrar(
      forPlugin: "BuzzNavigationGlassButton"
    ) {
      navigationGlassRegistrar.register(
        NavigationGlassButtonFactory(messenger: messenger),
        withId: "buzz/navigation_glass"
      )
    }

    engine.registrar(forPlugin: "BuzzNavigationGlassGroup")?.register(
      NavigationGlassGroupFactory(messenger: messenger),
      withId: "buzz/navigation_glass_group"
    )

    engine.registrar(forPlugin: "BuzzHomeTabs")?.register(
      NativeHomeTabsFactory(messenger: messenger), withId: "buzz/home_tabs"
    )

    if let toolStripRegistrar = engine.registrar(
      forPlugin: "BuzzComposerToolStripGlass"
    ) {
      toolStripRegistrar.register(
        ComposerToolStripGlassFactory(messenger: toolStripRegistrar.messenger()),
        withId: "buzz/composer_tool_strip_glass"
      )
    }

    if let stickyDateGlassRegistrar = engine.registrar(
      forPlugin: "BuzzStickyDateGlassHeader"
    ) {
      stickyDateGlassRegistrar.register(
        StickyDateGlassHeaderFactory(messenger: messenger),
        withId: "buzz/sticky_date_glass"
      )
    }

    if let themePaginationGlassRegistrar = engine.registrar(
      forPlugin: "BuzzThemePaginationGlassControl"
    ) {
      themePaginationGlassRegistrar.register(
        ThemePaginationGlassControlFactory(messenger: messenger),
        withId: "buzz/theme_pagination_glass"
      )
    }
    engine.registrar(forPlugin: "BuzzNativePresenceMenu")?.register(
      NativePresenceMenuFactory(messenger: messenger), withId: "buzz/presence_menu"
    )

    nativeProfileSetupCoordinator = NativeProfileSetupCoordinator(messenger: messenger) { [weak self] engine in
      let channel = FlutterMethodChannel(name: "buzz/media_upload", binaryMessenger: engine.binaryMessenger)
      channel.setMethodCallHandler { [weak self] call, result in self?.handleMediaUploadMethodCall(call, result: result) }
    }
    nativeCommunityEntryCoordinator = NativeCommunityEntryCoordinator(messenger: messenger)
  }

  /// The coordinators that present on the scene's view controller. Each
  /// scene's engine gets its own.
  private func attachCoordinators(
    to controller: FlutterViewController, messenger: FlutterBinaryMessenger
  ) {
    nativeMessagePresentationCoordinator = NativeMessagePresentationCoordinator(
      messenger: messenger, parentViewController: controller)
    nativePhotoZoomCoordinator = NativePhotoZoomCoordinator(
      messenger: messenger, parentViewController: controller)
    nativeAttachmentPopoverCoordinator = NativeAttachmentPopoverCoordinator(
      messenger: messenger, parentViewController: controller)
    nativeEmojiPickerCoordinator = NativeEmojiPickerCoordinator(
      messenger: messenger, parentViewController: controller)
    nativeCreateChannelSheetCoordinator = NativeCreateChannelSheetCoordinator(
      messenger: messenger, parentViewController: controller)
    nativeChannelActionsSheetCoordinator = NativeChannelActionsSheetCoordinator(
      messenger: messenger, parentViewController: controller)
    nativeAddMembersSheetCoordinator = NativeAddMembersSheetCoordinator(
      messenger: messenger, parentViewController: controller)
    nativeConfirmationDialogCoordinator = NativeConfirmationDialogCoordinator(
      messenger: messenger, parentViewController: controller)
    nativeProfileTextEditorCoordinator = NativeProfileTextEditorCoordinator(
      messenger: messenger, parentViewController: controller)
  }

  private func detachCoordinators() {
    nativeMessagePresentationCoordinator = nil
    nativePhotoZoomCoordinator = nil
    nativeAttachmentPopoverCoordinator = nil
    nativeEmojiPickerCoordinator = nil
    nativeCreateChannelSheetCoordinator = nil
    nativeChannelActionsSheetCoordinator = nil
    nativeAddMembersSheetCoordinator = nil
    nativeConfirmationDialogCoordinator = nil
    nativeProfileTextEditorCoordinator = nil
  }

  func handleAgeSignalMethodCall(
    _ call: FlutterMethodCall,
    viewController: UIViewController?,
    result: @escaping FlutterResult
  ) {
    // iOS can retire the request in process. The generation fence prevents
    // a late result from the cancelled task from completing a fresh request.
    if call.method == "cancelAgeSignalRequest" || call.method == "restartForAgeSignal" {
      cancelAgeSignalRequest()
      result(true)
      return
    }
    guard call.method == "requestAgeSignal" else {
      result(FlutterMethodNotImplemented)
      return
    }
    guard #available(iOS 26.0, *) else {
      result(Self.noAgeSignalResponse)
      return
    }
    guard let viewController else {
      result(
        FlutterError(
          code: "age_signal_unavailable",
          message: "The age signal presenter is unavailable.",
          details: nil
        )
      )
      return
    }

    let requestID = UUID()
    ageSignalRequestID = requestID
    ageSignalResult = result
    let request = requestPlatformAgeSignal
    ageSignalTask = Task { @MainActor [weak self] in
      do {
        let payload = try await request(viewController)
        self?.completeAgeSignalRequest(requestID, value: payload)
      } catch {
        self?.completeAgeSignalRequest(
          requestID,
          value:
          FlutterError(
            code: "age_signal_unavailable",
            message: "The age signal request failed.",
            details: String(describing: type(of: error))
          )
        )
      }
    }
  }

  @MainActor
  private static func platformAgeSignal(_ viewController: UIViewController) async throws -> [String: Any] {
    guard #available(iOS 26.0, *) else { return noAgeSignalResponse }
    let response = try await AgeRangeService.shared.requestAgeRange(ageGates: 18, in: viewController)
    switch response {
    case .declinedSharing:
      return noAgeSignalResponse
    case .sharing(let range):
      return BuzzAgeSignalPayload.sharing(
        exclusiveUpperBound: range.upperBound, lowerBound: range.lowerBound)
    @unknown default:
      throw NSError(domain: "BuzzAgeSignal", code: 1,
        userInfo: [NSLocalizedDescriptionKey: "Unsupported age signal response"])
    }
  }

  private func completeAgeSignalRequest(_ requestID: UUID, value: Any?) {
    guard ageSignalRequestID == requestID, let result = ageSignalResult else { return }
    ageSignalRequestID = nil
    ageSignalResult = nil
    ageSignalTask = nil
    result(value)
  }

  private func cancelAgeSignalRequest() {
    let result = ageSignalResult
    ageSignalRequestID = nil
    ageSignalResult = nil
    ageSignalTask?.cancel()
    ageSignalTask = nil
    result?(
      FlutterError(
        code: "age_signal_cancelled",
        message: "The age signal request was cancelled.",
        details: nil
      )
    )
  }

  private static let noAgeSignalResponse: [String: Any] = [
    "status": "noSignal",
    "ageUpper": NSNull(),
  ]

  /// A durable Application Support directory excluded from device backups.
  private static func backupExcludedSupportDirectory(_ name: String) -> String? {
    guard
      var directory = FileManager.default.urls(
        for: .applicationSupportDirectory, in: .userDomainMask
      ).first?.appendingPathComponent(name, isDirectory: true)
    else { return nil }
    do {
      try FileManager.default.createDirectory(
        at: directory, withIntermediateDirectories: true)
      var values = URLResourceValues()
      values.isExcludedFromBackup = true
      try directory.setResourceValues(values)
      return directory.path
    } catch {
      return nil
    }
  }

  private static func handleQrScannerMethodCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "cameraCutoutFrame":
      #if canImport(UIKit, _version: 9127.0.85)
      if #available(iOS 27.1, *),
         let scene = UIApplication.shared.connectedScenes
           .compactMap({ $0 as? UIWindowScene })
           .first(where: { $0.activationState == .foregroundActive }),
         let window = scene.windows.first(where: { $0.isKeyWindow }) {
        if window.reservedRegions(kind: .division).contains(where: { $0.isActive }) {
          result(nil)
          return
        }
        let bounds = window.bounds
        // Closed Duo displays may omit Flutter display features. UIKit still
        // owns the physical occlusion; remove its interactive clearance.
        for region in window.reservedRegions(kind: .occlusion) where region.isActive {
          let rect = region.frame.inset(by: region.margins)
          let isCamera = abs(rect.width - rect.height) < 1
            && rect.minX > 0 && rect.minY > 0
            && rect.maxX < bounds.width && rect.maxY < bounds.height
            && rect.width < bounds.width / 4
          guard rect.width > 0, rect.height > 0, isCamera else { continue }
          let values: [Double] = [
            Double(rect.minX), Double(rect.minY), Double(rect.width),
            Double(rect.height), Double(bounds.width), Double(bounds.height)
          ]
          result(values)
          return
        }
      }
      #endif
      result(nil)
    case "previewRotationQuarterTurns":
      // The plugin reads connectedScenes.first, which can be the inactive
      // cover scene on Duo. Resolve the angle against the visible preview host.
      if let scene = UIApplication.shared.connectedScenes
           .compactMap({ $0 as? UIWindowScene })
           .first(where: { $0.activationState == .foregroundActive }),
         let window = scene.windows.first(where: { $0.isKeyWindow }),
         let camera = AVCaptureDevice.DiscoverySession(
           deviceTypes: [.builtInTripleCamera, .builtInDualCamera, .builtInWideAngleCamera],
           mediaType: .video, position: .back
         ).devices.first {
        let coordinator = AVCaptureDevice.RotationCoordinator(device: camera, previewLayer: window.layer)
        let angle = coordinator.videoRotationAngleForHorizonLevelPreview
        let orientation = call.arguments as? String
        let legacyAngle: CGFloat
        switch orientation {
        case "landscapeLeft": legacyAngle = 180
        case "landscapeRight": legacyAngle = 0
        case "portraitDown": legacyAngle = 270
        default: legacyAngle = 90
        }
        result(Int(((angle - legacyAngle) / 90).rounded()))
        return
      }
      result(0)
    case "usesDynamicIslandQrScannerPortal":
      #if canImport(UIKit, _version: 9127.0.85)
      if #available(iOS 27.1, *),
         let scene = UIApplication.shared.connectedScenes
           .compactMap({ $0 as? UIWindowScene })
           .first(where: { $0.activationState == .foregroundActive }),
         let window = scene.windows.first(where: { $0.isKeyWindow }),
         window.reservedRegions(kind: .division).contains(where: { $0.isActive }) {
        result(false)
        return
      }
      #endif
      result(
        UIDevice.current.userInterfaceIdiom == .phone
          && usesDynamicIslandQrScannerPortal(
            safeAreaTopInset: activeWindowSafeAreaTopInset()
          )
      )
    case "setDynamicIslandScannerStatusBarHidden":
      guard let hidden = call.arguments as? Bool else {
        result(
          FlutterError(
            code: "invalid_arguments",
            message: "Expected a Bool status-bar visibility value.",
            details: nil
          )
        )
        return
      }
      let controller = UIApplication.shared.connectedScenes
        .compactMap { $0 as? UIWindowScene }
        .flatMap(\.windows)
        .compactMap { $0.rootViewController as? BuzzFlutterViewController }
        .first
      controller?.setScannerStatusBarHidden(hidden)
      result(nil)
    case "performDynamicIslandQrScanSuccessHaptic":
      let generator = UINotificationFeedbackGenerator()
      generator.prepare()
      generator.notificationOccurred(.success)
      result(nil)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  static func usesDynamicIslandQrScannerPortal(
    safeAreaTopInset: CGFloat
  ) -> Bool {
    safeAreaTopInset > 50
  }

  private static func activeWindowSafeAreaTopInset() -> CGFloat {
    UIApplication.shared.connectedScenes
      .compactMap { $0 as? UIWindowScene }
      .filter { $0.activationState == .foregroundActive }
      .flatMap(\.windows)
      .first(where: \.isKeyWindow)?
      .safeAreaInsets.top ?? 0
  }

  override func application(
    _ application: UIApplication,
    didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data
  ) {
    super.application(application, didRegisterForRemoteNotificationsWithDeviceToken: deviceToken)
    apnsDeviceToken = deviceToken
    apnsRegistrationBuffer.recordToken(deviceToken)
  }

  override func application(
    _ application: UIApplication,
    didFailToRegisterForRemoteNotificationsWithError error: Error
  ) {
    super.application(application, didFailToRegisterForRemoteNotificationsWithError: error)
    apnsRegistrationBuffer.recordError(error.localizedDescription)
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    willPresent notification: UNNotification,
    withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
  ) {
    let userInfo = notification.request.content.userInfo
    if let target = BuzzPushNavigationTarget.decodeIfPresent(from: userInfo),
      let reference = userInfo[BuzzPushResolution.replyReferenceKey] as? [String: String],
      homeVoiceNotifications.withLock({ turns in
        turns.contains { request, turn in
          turn.matches(target, reference: reference, requestID: request, now: Date())
        }
      })
    {
      completionHandler([])
      return
    }
    super.userNotificationCenter(center, willPresent: notification, withCompletionHandler: completionHandler)
  }

  override func userNotificationCenter(
    _ center: UNUserNotificationCenter,
    didReceive response: UNNotificationResponse,
    withCompletionHandler completionHandler: @escaping () -> Void
  ) {
    // The scene that ran the engine may have disconnected since launch.
    ensureEngine()
    if notificationReplyBridge.handle(response, center: center, completion: completionHandler) {
      return
    }
    BuzzPushNotificationResponseCoordinator.handle(
      actionIdentifier: response.actionIdentifier,
      userInfo: response.notification.request.content.userInfo,
      onTarget: { target in
        pushNavigationBuffer.record(target)
        deliverPushNavigationTarget(target)
      },
      forwardToFlutter: { pluginCompletion in
        self.forwardPushNotificationResponseToFlutter(
          center,
          response: response,
          completion: pluginCompletion
        )
      },
      completion: completionHandler
    )
  }

  private func forwardPushNotificationResponseToFlutter(
    _ center: UNUserNotificationCenter,
    response: UNNotificationResponse,
    completion: @escaping () -> Void
  ) {
    super.userNotificationCenter(
      center,
      didReceive: response,
      withCompletionHandler: completion
    )
  }

  private func deliverPushNavigationTarget(_ target: BuzzPushNavigationTarget) {
    pushChannel?.invokeMethod(
      "notificationOpened",
      arguments: target.flutterArguments
    ) { [weak self] result in
      guard result as? String == "handled" else { return }
      self?.pushNavigationBuffer.remove(ifMatching: target)
    }
  }

  private func handlePushMethodCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    if pushSnapshotBridge.handle(call, result: result)
      || notificationReplyBridge.handle(call, result: result)
    {
      return
    }
    switch call.method {
    case "homeVoiceNotification":
      if let arguments = call.arguments as? [String: Any],
        let eventID = arguments["eventId"] as? String,
        let channelID = arguments["channelId"] as? String,
        let bestiePubkey = arguments["bestiePubkey"] as? String,
        let communityID = arguments["communityId"] as? String,
        let register = arguments["register"] as? Bool
      {
        let now = Date()
        homeVoiceNotifications.withLock { pending in
          pending = pending.filter { $0.value.expires > now }
          pending[eventID] = register ? BuzzHomeVoiceNotification(
            communityID: communityID, channelID: channelID, sender: bestiePubkey,
            acceptedReply: arguments["replyId"] as? String, observeDirect: arguments["observeDirect"] as? Bool == true,
            expires: now.addingTimeInterval(120)
          ) : nil
        }
      }
      result(nil)
    case "startRegistration":
      startPushRegistration(result: result)
    case "takePendingNotificationResponse":
      result(pushNavigationBuffer.take()?.flutterArguments)
    case "endpointGrants":
      do {
        guard let arguments = call.arguments as? [String: Any],
          let gatewayText = arguments["gatewayUrl"] as? String,
          let gatewayURL = URL(string: gatewayText)
        else { throw BuzzDevPushEnrollmentError.invalidGatewayURL }
        let driver = try BuzzDevPushEnrollmentDriver(
          gatewayBaseURL: gatewayURL,
          store: endpointGrantStore,
          appAttestKeychainAccessGroup: pushKeychainAccessGroup
        )
        result(try driver.endpointGrants().map(\.flutterArguments))
      } catch {
        result(
          FlutterError(
            code: "endpoint_grant_read_failed",
            message: "Unable to read persisted push endpoint grants.",
            details: error.localizedDescription
          )
        )
      }
    case "enrollPush":
      handleDevPushEnrollment(call, result: result)
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  private func startPushRegistration(result: @escaping FlutterResult) {
    UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .badge, .sound]) {
      _, error in
      if let error {
        os_log(
          "Buzz notification authorization request failed: %{public}@",
          type: .error,
          error.localizedDescription
        )
      }
    }
    // APNs token registration is independent from display authorization. A
    // denied or failed prompt must not prevent gateway enrollment and leases.
    UIApplication.shared.registerForRemoteNotifications()
    result(nil)
  }

  private func handleDevPushEnrollment(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    guard enrollmentTask == nil else {
      result(
        FlutterError(
          code: "enrollment_in_progress",
          message: "Development push enrollment is already running.",
          details: nil
        )
      )
      return
    }
    guard let deviceToken = apnsDeviceToken else {
      result(
        FlutterError(
          code: "missing_apns_token",
          message: "APNs has not supplied a device token.",
          details: nil
        )
      )
      return
    }
    guard !deviceToken.isEmpty else {
      result(
        FlutterError(
          code: "invalid_apns_token",
          message: "APNs supplied an empty device token.",
          details: nil
        )
      )
      return
    }
    guard let arguments = call.arguments as? [String: Any],
      let relayText = arguments["relayUrl"] as? String,
      let relayURL = URL(string: relayText),
      let gatewayText = arguments["gatewayUrl"] as? String,
      let gatewayURL = URL(string: gatewayText)
    else {
      result(
        FlutterError(
          code: "invalid_arguments",
          message: "Development push enrollment requires relayUrl and gatewayUrl.",
          details: nil
        )
      )
      return
    }

    do {
      let driver = try BuzzDevPushEnrollmentDriver(
        gatewayBaseURL: gatewayURL,
        store: endpointGrantStore,
        appAttestKeychainAccessGroup: Bundle.main.object(
          forInfoDictionaryKey: "BuzzKeychainAccessGroup"
        ) as? String
      )
      enrollmentTask = Task { [weak self] in
        defer { self?.enrollmentTask = nil }
        do {
          let record = try await driver.enroll(
            deviceToken: deviceToken,
            relayURL: relayURL
          )
          await MainActor.run { result(record.flutterArguments) }
        } catch BuzzDevPushEnrollmentError.invalidGatewayResponse(let route) {
          // Its own code, with no text from the reply, so Dart can report
          // contract drift without parsing messages. The details are only the
          // fixed route label, so local logs still tell the routes apart.
          await MainActor.run {
            result(
              FlutterError(
                code: "gateway_response_invalid",
                message: "The push gateway sent a response the app cannot read.",
                details: route
              )
            )
          }
        } catch {
          await MainActor.run {
            result(
              FlutterError(
                code: "dev_enrollment_failed",
                message: "Development push enrollment failed.",
                details: error.localizedDescription
              )
            )
          }
        }
      }
    } catch {
      result(
        FlutterError(
          code: "dev_enrollment_configuration_failed",
          message: "Development push enrollment is not configured.",
          details: error.localizedDescription
        )
      )
    }
  }

  private func handleMediaUploadMethodCall(
    _ call: FlutterMethodCall,
    result: @escaping FlutterResult
  ) {
    switch call.method {
    case "sanitizeImageForUpload":
      guard
        let arguments = call.arguments as? [String: Any],
        let typedData = arguments["bytes"] as? FlutterStandardTypedData,
        let mimeType = arguments["mimeType"] as? String
      else {
        result(
          FlutterError(
            code: "invalid_arguments",
            message: "Expected image bytes and mime type.",
            details: nil
          )
        )
        return
      }

      guard let image = UIImage(data: typedData.data) else {
        result(
          FlutterError(
            code: "sanitize_failed",
            message: "Unable to decode picked image.",
            details: nil
          )
        )
        return
      }

      do {
        guard let sanitizedData = try MediaSanitizer.sanitizeImage(image, mimeType: mimeType) else {
          result(
            FlutterError(
              code: "sanitize_failed",
              message: "Unable to sanitize picked image.",
              details: mimeType
            )
          )
          return
        }
        result(FlutterStandardTypedData(bytes: sanitizedData))
      } catch {
        result(
          FlutterError(
            code: "sanitize_failed",
            message: "Unable to sanitize picked image.",
            details: mimeType
          )
        )
      }
    case "transcodeImageToJpeg":
      guard let typedData = call.arguments as? FlutterStandardTypedData else {
        result(
          FlutterError(
            code: "invalid_arguments",
            message: "Expected raw image bytes.",
            details: nil
          )
        )
        return
      }

      guard let image = UIImage(data: typedData.data) else {
        result(
          FlutterError(
            code: "transcode_failed",
            message: "Unable to convert picked image to JPEG.",
            details: nil
          )
        )
        return
      }

      do {
        guard let jpegData = try MediaSanitizer.encodeJpeg(image) else {
          result(
            FlutterError(
              code: "transcode_failed",
              message: "Unable to convert picked image to JPEG.",
              details: nil
            )
          )
          return
        }
        result(FlutterStandardTypedData(bytes: jpegData))
      } catch {
        result(
          FlutterError(
            code: "transcode_failed",
            message: "Unable to convert picked image to JPEG.",
            details: nil
          )
        )
      }
    case "transcodeVideoToMp4":
      guard let sourcePath = call.arguments as? String else {
        result(
          FlutterError(
            code: "invalid_arguments",
            message: "Expected source file path as String.",
            details: nil
          )
        )
        return
      }
      transcodeVideoToMp4(sourcePath: sourcePath, result: result)
    case "packageVoiceNoteForUpload":
      guard let sourcePath = call.arguments as? String else {
        result(
          FlutterError(
            code: "invalid_arguments",
            message: "Expected source file path as String.",
            details: nil
          )
        )
        return
      }
      VoiceNotePackager.package(sourcePath: sourcePath, result: result)
    case "generateVideoPoster":
      guard let sourcePath = call.arguments as? String else {
        result(
          FlutterError(
            code: "invalid_arguments",
            message: "Expected source file path as String.",
            details: nil
          )
        )
        return
      }
      generateVideoPoster(sourcePath: sourcePath, result: result)
    case "clipboardHasImage":
      result(UIPasteboard.general.hasImages)
    case "readClipboardImage":
      guard let imageData = Self.clipboardImageData(from: UIPasteboard.general) else {
        result(nil)
        return
      }
      result(FlutterStandardTypedData(bytes: imageData))
    default:
      result(FlutterMethodNotImplemented)
    }
  }

  static func clipboardImageData(from pasteboard: UIPasteboard) -> Data? {
    if let pngData = pasteboard.data(forPasteboardType: "public.png") {
      return pngData
    }
    if let jpegData = pasteboard.data(forPasteboardType: "public.jpeg") {
      return jpegData
    }
    for imageType in ["public.heic", "public.heif", "org.webmproject.webp", "com.compuserve.gif"] {
      if let imageData = pasteboard.data(forPasteboardType: imageType) {
        return imageData
      }
    }
    guard let image = pasteboard.image else {
      return nil
    }
    return image.pngData()
  }

  private func transcodeVideoToMp4(
    sourcePath: String,
    result: @escaping FlutterResult
  ) {
    let sourceURL = URL(fileURLWithPath: sourcePath)
    let asset = AVURLAsset(url: sourceURL)

    // Do not export the source asset directly. An iPhone video can carry GPS,
    // spatial-video, and other data tracks even when its user-visible metadata
    // is cleared. A fresh composition copies only one video and one audio
    // track, so those private channels cannot reach the relay.
    let composition = AVMutableComposition()
    guard
      let sourceVideo = asset.tracks(withMediaType: .video).first,
      let destinationVideo = composition.addMutableTrack(
        withMediaType: .video,
        preferredTrackID: kCMPersistentTrackID_Invalid
      )
    else {
      result(
        FlutterError(
          code: "transcode_failed",
          message: "The selected file does not contain a video track.",
          details: nil
        )
      )
      return
    }

    do {
      let sourceAudio = asset.tracks(withMediaType: .audio).first
      let insertionTimes = Self.relativeTrackInsertionTimes(
        videoStart: sourceVideo.timeRange.start,
        audioStart: sourceAudio?.timeRange.start
      )
      try destinationVideo.insertTimeRange(
        sourceVideo.timeRange,
        of: sourceVideo,
        at: insertionTimes.video
      )
      destinationVideo.preferredTransform = sourceVideo.preferredTransform

      if let sourceAudio,
        let destinationAudio = composition.addMutableTrack(
          withMediaType: .audio,
          preferredTrackID: kCMPersistentTrackID_Invalid
        )
      {
        try destinationAudio.insertTimeRange(
          sourceAudio.timeRange,
          of: sourceAudio,
          at: insertionTimes.audio ?? .zero
        )
      }
    } catch {
      result(
        FlutterError(
          code: "transcode_failed",
          message: error.localizedDescription,
          details: nil
        )
      )
      return
    }

    guard
      let exportSession = AVAssetExportSession(
        asset: composition,
        // Passthrough preserves the source's HEVC codec and container
        // metadata. Buzz accepts only canonical H.264/AAC MP4s with no
        // metadata channels, so re-encode instead of copying the movie.
        presetName: AVAssetExportPresetMediumQuality
      )
    else {
      result(
        FlutterError(
          code: "transcode_failed",
          message: "Unable to create export session.",
          details: nil
        )
      )
      return
    }

    let outputURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString)
      .appendingPathExtension("mp4")

    exportSession.outputURL = outputURL
    exportSession.outputFileType = .mp4
    exportSession.shouldOptimizeForNetworkUse = true
    // `forSharing()` intentionally retains playback metadata. The relay
    // rejects every descriptive metadata channel to avoid leaking location or
    // other private information, so write no source metadata at all.
    exportSession.metadata = []
    exportSession.metadataItemFilter = nil

    exportSession.exportAsynchronously {
      switch exportSession.status {
      case .completed:
        do {
          // AVFoundation writes a standard sample-dependency table (`sdtp`).
          // Older Buzz relays mistook that playback-only box for metadata. Keep
          // its size and payload in a `free` box so chunk offsets stay valid and
          // uploads work before those relays receive the validator fix.
          try MP4Canonicalizer.neutralizeSampleDependencyBoxes(at: outputURL)
          result(outputURL.path)
        } catch {
          try? FileManager.default.removeItem(at: outputURL)
          result(
            FlutterError(
              code: "transcode_failed",
              message: "Unable to canonicalize transcoded video.",
              details: error.localizedDescription
            )
          )
        }
      default:
        let errorMessage =
          exportSession.error?.localizedDescription
          ?? "Video transcoding failed with status \(exportSession.status.rawValue)."
        result(
          FlutterError(
            code: "transcode_failed",
            message: errorMessage,
            details: nil
          )
        )
        // Clean up partial output on failure.
        try? FileManager.default.removeItem(at: outputURL)
      }
    }
  }

  static func relativeTrackInsertionTimes(
    videoStart: CMTime,
    audioStart: CMTime?
  ) -> (video: CMTime, audio: CMTime?) {
    guard let audioStart else {
      return (video: .zero, audio: nil)
    }

    let timelineStart =
      CMTimeCompare(audioStart, videoStart) < 0 ? audioStart : videoStart
    return (
      video: CMTimeSubtract(videoStart, timelineStart),
      audio: CMTimeSubtract(audioStart, timelineStart)
    )
  }

  private func generateVideoPoster(
    sourcePath: String,
    result: @escaping FlutterResult
  ) {
    DispatchQueue.global(qos: .userInitiated).async {
      let asset = AVURLAsset(url: URL(fileURLWithPath: sourcePath))
      let generator = AVAssetImageGenerator(asset: asset)
      generator.appliesPreferredTrackTransform = true
      generator.maximumSize = CGSize(width: 720, height: 720)
      generator.requestedTimeToleranceBefore = .positiveInfinity
      generator.requestedTimeToleranceAfter = .positiveInfinity

      do {
        let durationSeconds = CMTimeGetSeconds(asset.duration)
        let middleTime =
          durationSeconds.isFinite && durationSeconds > 0
          ? min(durationSeconds / 2, 1)
          : 0
        let candidateTimes = [0, 0.1, middleTime]
        var posterImage: CGImage?
        var lastError: Error?

        for seconds in candidateTimes {
          do {
            posterImage = try generator.copyCGImage(
              at: CMTime(seconds: seconds, preferredTimescale: 600),
              actualTime: nil
            )
            if posterImage != nil { break }
          } catch {
            lastError = error
          }
        }

        guard let posterImage else {
          throw lastError
            ?? NSError(
              domain: "BuzzVideoPoster",
              code: 1,
              userInfo: [NSLocalizedDescriptionKey: "Unable to decode a video frame."]
            )
        }
        guard let jpegData = try MediaSanitizer.encodeJpeg(UIImage(cgImage: posterImage)) else {
          throw NSError(
            domain: "BuzzVideoPoster",
            code: 2,
            userInfo: [NSLocalizedDescriptionKey: "Unable to encode video poster."]
          )
        }
        DispatchQueue.main.async {
          result(FlutterStandardTypedData(bytes: jpegData))
        }
      } catch {
        DispatchQueue.main.async {
          result(
            FlutterError(
              code: "poster_failed",
              message: "Unable to create a video preview.",
              details: error.localizedDescription
            )
          )
        }
      }
    }
  }
}

/// Speaks one Home response and signals when the microphone can be reopened.
private final class HomeSpeech: NSObject, AVSpeechSynthesizerDelegate {
  private let synthesizer = AVSpeechSynthesizer()
  private var pending: (utterance: AVSpeechUtterance, result: FlutterResult)?
  private var nova: HomeNovaPlayback?

  init(messenger: FlutterBinaryMessenger) {
    super.init()
    synthesizer.delegate = self
    synthesizer.usesApplicationAudioSession = false
    FlutterMethodChannel(name: "buzz/home_speech", binaryMessenger: messenger)
      .setMethodCallHandler { [weak self] call, result in
        guard let self else { result(false); return }
        switch call.method {
        case "beginNova":
          stop()
          nova = HomeNovaPlayback()
          result(nova != nil)
        case "appendNova":
          guard let nova, let bytes = call.arguments as? FlutterStandardTypedData else {
            result(false)
            return
          }
          result(nova.append(bytes.data))
        case "finishNova":
          if let nova {
            nova.finish(result)
          } else {
            result(false)
          }
        case "speak":
          guard let text = call.arguments as? String, !text.isEmpty else {
            result(false)
            return
          }
          stop()
          let utterance = AVSpeechUtterance(string: text)
          pending = (utterance, result)
          synthesizer.speak(utterance)
        case "stop":
          stop()
          result(nil)
        default:
          result(FlutterMethodNotImplemented)
        }
      }
  }

  private func stop() {
    nova?.stop(completed: false)
    nova = nil
    let previous = pending
    pending = nil
    synthesizer.stopSpeaking(at: .immediate)
    previous?.result(false)
  }

  private func finish(_ utterance: AVSpeechUtterance, completed: Bool) {
    guard let pending, pending.utterance === utterance else { return }
    self.pending = nil
    pending.result(completed)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
    finish(utterance, completed: true)
  }

  func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
    finish(utterance, completed: false)
  }
}

/// Plays OpenAI’s 24 kHz mono PCM as it arrives, keeping replies cancellable.
private final class HomeNovaPlayback {
  private let engine = AVAudioEngine()
  private let player = AVAudioPlayerNode()
  private let format: AVAudioFormat
  private let session = AVAudioSession.sharedInstance()
  private let priorCategory: AVAudioSession.Category
  private let priorMode: AVAudioSession.Mode
  private let priorOptions: AVAudioSession.CategoryOptions
  private var queued = 0
  private var result: FlutterResult?
  private var stopped = false

  init?() {
    guard let format = AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1) else {
      return nil
    }
    self.format = format
    priorCategory = session.category
    priorMode = session.mode
    priorOptions = session.categoryOptions
    engine.attach(player)
    engine.connect(player, to: engine.mainMixerNode, format: format)
    do {
      try session.setCategory(.playback, mode: .spokenAudio, options: .duckOthers)
      try session.setActive(true)
      try engine.start()
    } catch {
      stop(completed: false)
      return nil
    }
  }

  func append(_ data: Data) -> Bool {
    guard !stopped, !data.isEmpty, data.count.isMultiple(of: 2),
      let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(data.count / 2)),
      let samples = buffer.floatChannelData?[0] else { return false }
    buffer.frameLength = buffer.frameCapacity
    data.withUnsafeBytes { raw in
      let bytes = raw.bindMemory(to: UInt8.self)
      for i in 0..<Int(buffer.frameLength) {
        let sample = UInt16(bytes[i * 2]) | (UInt16(bytes[i * 2 + 1]) << 8)
        samples[i] = Float(Int16(bitPattern: sample)) / 32_768
      }
    }
    queued += 1
    player.scheduleBuffer(buffer, completionCallbackType: .dataPlayedBack) { [weak self] _ in
      DispatchQueue.main.async {
        guard let self, !self.stopped else { return }
        self.queued -= 1
        if self.queued == 0 && self.result != nil { self.stop(completed: true) }
      }
    }
    if !player.isPlaying { player.play() }
    return true
  }

  func finish(_ reply: @escaping FlutterResult) {
    result = reply
    if queued == 0 { stop(completed: true) }
  }

  func stop(completed: Bool) {
    guard !stopped else { return }
    stopped = true
    player.stop()
    engine.stop()
    if session.category == .playback && session.mode == .spokenAudio {
      try? session.setActive(false, options: .notifyOthersOnDeactivation)
      try? session.setCategory(priorCategory, mode: priorMode, options: priorOptions)
    }
    let reply = result
    result = nil
    reply?(completed)
  }
}
