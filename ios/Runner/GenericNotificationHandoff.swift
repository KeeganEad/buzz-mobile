import BuzzPushKit
import Flutter
import UIKit

/// Handles `communitySeenInForeground` on the push channel: Flutter's report that
/// the app is on screen with a community's relay connected. From then on the app
/// shows what is unread there, so the generic "You have a new message."
/// notifications that waited on that community are removed, and the notification
/// extension stops replacing them with messages the app has already shown.
final class GenericNotificationHandoff {
  static let method = "communitySeenInForeground"
  /// The app's own, over the app group and keychain group its `Info.plist` names.
  static let shared = GenericNotificationHandoff(
    handoff: BuzzNotificationEnvironment(bundle: .main).makeForegroundHandoff(
      center: BuzzUserNotificationRepairCenter(selectedCommunityID: { nil })))

  private let isActive: () -> Bool
  private let makeHandoff: () -> BuzzForegroundHandoff
  private lazy var handoff: BuzzForegroundHandoff = makeHandoff()

  /// - Parameters:
  ///   - handoff: Built on the first report.
  ///   - isActive: Whether the app is on screen. Flutter can't be trusted to know:
  ///     a launch in the background, as for a notification reply, starts it in its
  ///     resumed state.
  init(
    handoff: @escaping @autoclosure () -> BuzzForegroundHandoff,
    isActive: @escaping () -> Bool = { UIApplication.shared.applicationState == .active }
  ) {
    makeHandoff = handoff
    self.isActive = isActive
  }

  /// Returns false for any other call. Answers Flutter with true once the report is
  /// recorded and the notifications it settles are removed, and with false, having
  /// done nothing, when the app is not on screen. Call on the main thread.
  func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) -> Bool {
    guard call.method == Self.method else { return false }
    guard let arguments = call.arguments as? [String: Any],
      let communityID = arguments["communityId"] as? String, !communityID.isEmpty
    else {
      result(
        FlutterError(
          code: "invalid_arguments",
          message: "communitySeenInForeground requires a communityId.",
          details: nil))
      return true
    }
    guard isActive() else {
      result(false)
      return true
    }
    handoff.communitySeen(communityID) { _ in
      DispatchQueue.main.async { result(true) }
    }
    return true
  }
}
