import Foundation

/// A notification in Notification Center, as much of it as the app's hand-off reads.
public struct BuzzDeliveredNotification {
  public let identifier: String
  public let userInfo: [AnyHashable: Any]

  public init(identifier: String, userInfo: [AnyHashable: Any]) {
    self.identifier = identifier
    self.userInfo = userInfo
  }
}

/// The Notification Center calls the app's hand-off makes. They are behind a
/// protocol so that tests can stand in for `UNUserNotificationCenter`.
public protocol BuzzGenericRepairCenter: AnyObject {
  func deliveredNotifications(completion: @escaping ([BuzzDeliveredNotification]) -> Void)
  /// Asks for the notifications to be removed. Returns before they are.
  func removeDelivered(identifiers: [String])
}

#if os(iOS)
  import UserNotifications

  /// The process's own `UNUserNotificationCenter`.
  public final class BuzzUserNotificationRepairCenter: BuzzGenericRepairCenter {
    private let center: UNUserNotificationCenter

    public init(center: UNUserNotificationCenter = .current()) {
      self.center = center
    }

    public func deliveredNotifications(
      completion: @escaping ([BuzzDeliveredNotification]) -> Void
    ) {
      center.getDeliveredNotifications { delivered in
        completion(
          delivered.map {
            BuzzDeliveredNotification(
              identifier: $0.request.identifier, userInfo: $0.request.content.userInfo)
          })
      }
    }

    public func removeDelivered(identifiers: [String]) {
      center.removeDeliveredNotifications(withIdentifiers: identifiers)
    }
  }
#endif
