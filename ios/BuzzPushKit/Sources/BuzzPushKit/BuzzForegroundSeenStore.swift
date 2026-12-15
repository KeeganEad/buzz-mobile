import Foundation

/// When the app was last open and connected to each community's relay. From that
/// moment the app shows what is unread there, so a generic notification that was
/// waiting on the community has nothing left to say.
public struct BuzzForegroundSeen: Equatable, Sendable {
  /// Whole seconds since 1970, by community id.
  let seenAt: [String: Int]

  /// The record of an app that has never been opened.
  public static let never = BuzzForegroundSeen(seenAt: [:])

  /// Whether the app has been open and connected to `communityID` at or after `date`.
  public func hasSeen(_ communityID: String, since date: Date) -> Bool {
    seenAt[communityID].map { $0 >= Int(date.timeIntervalSince1970.rounded(.down)) } ?? false
  }

  /// Whether a message sent at `createdAt` in `communityID` was there to read when
  /// the app was last open and connected. `createdAt` is the sender's clock, which
  /// a relay accepts a few minutes either side of its own.
  public func hasSeen(messageCreatedAt createdAt: Int, in communityID: String) -> Bool {
    seenAt[communityID].map { createdAt <= $0 } ?? false
  }

  /// Whether the app has taken over from a generic notification: since it arrived,
  /// the app has been open and connected to every community in `configured` that it
  /// waits on. One that waits on nothing is taken over once any community has been.
  public func covers(_ marker: BuzzGenericNotificationMarker, configured: Set<String>) -> Bool {
    configured.contains { hasSeen($0, since: marker.receivedAt) }
      && configured.filter(marker.isWaiting(on:)).allSatisfy {
        hasSeen($0, since: marker.receivedAt)
      }
  }

  /// Identifiers of the marked generic notifications among `delivered` that the app
  /// has taken over from. Anything without a readable marker is left out.
  public func takenOver(
    among delivered: [BuzzDeliveredNotification], configured: Set<String>
  ) -> [String] {
    delivered.filter { notification in
      BuzzGenericNotificationMarker.decodeIfPresent(from: notification.userInfo).map {
        covers($0, configured: configured)
      } ?? false
    }.map(\.identifier)
  }
}

/// Keeps ``BuzzForegroundSeen`` in the app group's defaults, where the app writes it
/// and the notification extension reads it.
public final class BuzzForegroundSeenStore: @unchecked Sendable {
  static let defaultsKey = "buzz.foreground_seen"

  private let defaults: UserDefaults?
  private let now: () -> Date

  /// Without `defaults` nothing is kept and no community counts as seen.
  public init(defaults: UserDefaults?, now: @escaping () -> Date = Date.init) {
    self.defaults = defaults
    self.now = now
  }

  /// The record as last written. A value this store would not have written reads as
  /// never seen, and so does a time later than now, which only a clock that has
  /// since been set back leaves behind.
  public func load() -> BuzzForegroundSeen {
    guard let stored = defaults?.dictionary(forKey: Self.defaultsKey) as? [String: Int] else {
      return .never
    }
    let latest = Int(now().timeIntervalSince1970.rounded(.down))
    return BuzzForegroundSeen(
      seenAt: stored.filter { !$0.key.isEmpty && $0.value > 0 && $0.value <= latest })
  }

  /// Records that the app is open and connected to `communityID` now. The newest
  /// ``BuzzPushPresentationCacheStore/maximumCommunities`` communities are kept.
  public func record(communityID: String) {
    guard let defaults, !communityID.isEmpty else { return }
    var seenAt = load().seenAt
    seenAt[communityID] = Int(now().timeIntervalSince1970.rounded(.down))
    let kept = seenAt.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
      .prefix(BuzzPushPresentationCacheStore.maximumCommunities)
    defaults.set(
      Dictionary(uniqueKeysWithValues: kept.map { ($0.key, $0.value) }),
      forKey: Self.defaultsKey)
  }
}

/// The app's side of handing generic notifications over: once the app is open and
/// connected to a community, it records that and removes the generic notifications
/// that were waiting on nothing else. It never adds a notification; what is unread
/// shows in the app.
public final class BuzzForegroundHandoff: @unchecked Sendable {
  private let store: BuzzForegroundSeenStore
  private let center: BuzzGenericRepairCenter
  private let configuredCommunityIDs: () -> [String]
  private let removeSavedAnswers: () -> Void
  /// Where the account snapshot is read, so that the caller's thread never is.
  private let queue = DispatchQueue(label: "buzz.notification.foreground-handoff", qos: .utility)

  /// - Parameters:
  ///   - center: Notification Center, as the app reaches it.
  ///   - configuredCommunityIDs: The communities in the account snapshot. A generic
  ///     notification that never learned which relay failed waits on all of them.
  ///     Reading them is a file read and a decode of the whole snapshot, so it is
  ///     called off the caller's thread, and only while a marked generic notification
  ///     is delivered.
  ///   - removeSavedAnswers: Deletes every answer the notification extension saved
  ///     from its relays to replace generic notifications with. Called, off the
  ///     caller's thread, when no marked generic notification is left.
  public init(
    store: BuzzForegroundSeenStore, center: BuzzGenericRepairCenter,
    configuredCommunityIDs: @escaping () -> [String],
    removeSavedAnswers: @escaping () -> Void = {}
  ) {
    self.store = store
    self.center = center
    self.configuredCommunityIDs = configuredCommunityIDs
    self.removeSavedAnswers = removeSavedAnswers
  }

  /// Call only while the app is on screen with `communityID`'s relay connected. The
  /// visit is recorded before this returns. Completes, on a queue of its own, with
  /// the identifiers of the generic notifications it asked to have removed.
  public func communitySeen(_ communityID: String, completion: @escaping ([String]) -> Void) {
    store.record(communityID: communityID)
    let seen = store.load()
    center.deliveredNotifications {
      [center, queue, configuredCommunityIDs, removeSavedAnswers] delivered in
      queue.async {
        // Usually no generic notification is showing, and then nothing is read.
        let marked = delivered.filter {
          BuzzGenericNotificationMarker.decodeIfPresent(from: $0.userInfo) != nil
        }
        guard !marked.isEmpty else {
          // Nor is anything saved then, usually. What is, was saved for a generic
          // notification the person has since swiped away.
          removeSavedAnswers()
          return completion([])
        }
        let takenOver = seen.takenOver(among: marked, configured: Set(configuredCommunityIDs()))
        if !takenOver.isEmpty { center.removeDelivered(identifiers: takenOver) }
        // With every generic notification gone, no pass has one to replace from what
        // was saved. While one is left, the next push decides what is still needed.
        if takenOver.count == marked.count { removeSavedAnswers() }
        completion(takenOver)
      }
    }
  }
}
