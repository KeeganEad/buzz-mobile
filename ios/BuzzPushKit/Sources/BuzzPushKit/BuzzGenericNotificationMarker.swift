import Foundation

/// Tags the generic "You have a new message." notification the service extension
/// delivers when it could not show a message, so a later run can find it among the
/// delivered notifications and knows what it was waiting for.
///
/// A notification that shows a message, the restricted fallback, and a generic one
/// whose message was claimed but had nothing to show carry no marker.
public struct BuzzGenericNotificationMarker: Equatable, Sendable {
  public static let userInfoKey = "buzz_generic"
  static let version = 1

  /// Why no message was shown.
  public enum Reason: String, CaseIterable, Sendable {
    /// The extension ran out of time before it knew the outcome.
    case expired
    /// No community could be queried: none had an account, key and policy.
    case notQueried = "not_queried"
    /// At least one community gave no usable answer, and no message was claimed. Its
    /// relay failed, or its key could not be read: either before it was asked, while
    /// other communities were queried, or by the time its answer came to be used.
    case relayFailed = "relay_failed"
    /// Every queried community answered, and none had a message not yet shown. No
    /// other community was left out because its key could not be read.
    case nothingNew = "nothing_new"
  }

  public let reason: Reason
  /// When the push reached the extension, in whole seconds.
  public let receivedAt: Date
  /// The communities that gave no usable answer: those that were asked, then those
  /// that were not because their key could not be read. Empty unless the reason is
  /// `relayFailed`; use `mayStandFor(messageIn:)` and `isWaiting(on:)` to ask what
  /// the notification may be replaced from and what it waits for.
  public let waitingOn: [String]

  init(reason: Reason, receivedAt: Date, waitingOn: [String] = []) {
    self.reason = reason
    self.receivedAt = Date(
      timeIntervalSince1970: receivedAt.timeIntervalSince1970.rounded(.down))
    self.waitingOn = waitingOn
  }

  /// The marker for a fallback prepared before the outcome is known. It is what gets
  /// delivered if the extension expires first.
  public static func expired(receivedAt: Date) -> BuzzGenericNotificationMarker {
    BuzzGenericNotificationMarker(reason: .expired, receivedAt: receivedAt)
  }

  /// The marker for a finished resolution, or nil when the notification must carry
  /// none: a message is shown, or one was claimed and no later push will offer it.
  public init?(outcome: BuzzPushResolveOutcome, receivedAt: Date) {
    guard outcome.resolution == nil, !outcome.claimedMessage else { return nil }
    // A community whose key could not be read gave no answer either, so the message
    // may be there. Naming it keeps the notification until it has been asked.
    let unanswered = outcome.failedCommunityIDs + outcome.deferredCommunityIDs
    if outcome.eligibleCommunityIDs.isEmpty {
      self.init(reason: .notQueried, receivedAt: receivedAt)
    } else if !unanswered.isEmpty {
      self.init(reason: .relayFailed, receivedAt: receivedAt, waitingOn: unanswered)
    } else {
      self.init(reason: .nothingNew, receivedAt: receivedAt)
    }
  }

  /// Whether a message in `communityID` may be the one this notification was sent
  /// for, so a repair may replace the notification with it. When the extension never
  /// learned which communities failed, that is every community. It is every community
  /// too when all of them answered with nothing new: a relay that had not caught up
  /// yet answers without the message, and offers it to a later pass.
  public func mayStandFor(messageIn communityID: String) -> Bool {
    switch reason {
    case .expired, .notQueried, .nothingNew: return true
    case .relayFailed: return waitingOn.contains(communityID)
    }
  }

  /// Whether the notification must stay until `communityID` has answered. One
  /// delivered after every community answered waits on none: the first pass that
  /// reaches a relay either finds it a message or removes it.
  public func isWaiting(on communityID: String) -> Bool {
    reason != .nothingNew && mayStandFor(messageIn: communityID)
  }

  /// Property-list values only, as notification `userInfo` requires.
  public var userInfoValue: [String: Any] {
    [
      "version": Self.version,
      "reason": reason.rawValue,
      "received_at": Int(receivedAt.timeIntervalSince1970),
      "waiting_on": waitingOn,
    ]
  }

  /// `userInfo` carrying `marker` in place of any marker it had, or none when nil.
  public static func setting(
    _ marker: BuzzGenericNotificationMarker?, in userInfo: [AnyHashable: Any]
  ) -> [AnyHashable: Any] {
    var userInfo = userInfo
    if let marker {
      userInfo[userInfoKey] = marker.userInfoValue
    } else {
      userInfo.removeValue(forKey: userInfoKey)
    }
    return userInfo
  }

  /// Decodes a marker, rejecting any other version and anything this version would
  /// not have written.
  public static func decodeIfPresent(
    from userInfo: [AnyHashable: Any]
  ) -> BuzzGenericNotificationMarker? {
    guard let raw = userInfo[userInfoKey] as? [String: Any],
      Set(raw.keys) == ["version", "reason", "received_at", "waiting_on"],
      integer(raw["version"]) == version,
      let reason = (raw["reason"] as? String).flatMap(Reason.init(rawValue:)),
      let seconds = integer(raw["received_at"]),
      seconds > 0,
      let receivedAt = date(wholeSeconds: seconds),
      let waitingOn = raw["waiting_on"] as? [String],
      waitingOn.count <= BuzzPushPresentationCacheStore.maximumCommunities,
      waitingOn.allSatisfy({ !$0.isEmpty }),
      waitingOn.isEmpty == (reason != .relayFailed)
    else {
      return nil
    }
    return BuzzGenericNotificationMarker(
      reason: reason, receivedAt: receivedAt, waitingOn: waitingOn)
  }

  /// A property-list integer. A cast to `Int` is not enough: once `userInfo` has been
  /// through serialization its numbers are `NSNumber`s, and the cast also takes a
  /// boolean and a floating-point number with a whole value.
  private static func integer(_ value: Any?) -> Int? {
    guard let number = value as? NSNumber,
      CFGetTypeID(number as CFTypeRef) != CFBooleanGetTypeID(),
      !CFNumberIsFloatType(number as CFNumber)
    else { return nil }
    return number as? Int
  }

  /// The date `seconds` after 1970, or nil when a date can't hold that second
  /// exactly. Such a marker could not be written again as it was read: the second
  /// would change, or be too large for an integer at all.
  private static func date(wholeSeconds seconds: Int) -> Date? {
    let date = Date(timeIntervalSince1970: TimeInterval(seconds))
    return Int(exactly: date.timeIntervalSince1970) == seconds ? date : nil
  }
}
