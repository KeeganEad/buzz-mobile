import Foundation

/// Starts an optional local read after a message and its notification sign-in are known.
public protocol BuzzVerifiedNameReading: Sendable {
  /// Returns immediately. A busy reader, an ineligible scope or unavailable storage
  /// may decline the attempt, without scheduling a retry.
  func begin(scope: BuzzNotificationCacheScope, senderPubkey: String)
    -> (any BuzzVerifiedNameRead)?
}

/// One best-effort attempt for one delivery. None of these operations waits on storage.
public protocol BuzzVerifiedNameRead: Sendable {
  /// Consumes the attempt, even if it is not ready. An eligible name must already
  /// be available; a late result cannot affect this notification.
  func takeIfReady(at now: Date) -> String?

  /// Discards the attempt. Queued work should not start after cancellation.
  func cancel()

  /// Runs `action` once on `queue` when the attempt settles: its read finished, with
  /// or without a name, or the attempt was taken or cancelled. An attempt that has
  /// already settled runs it right away. Delivery waits on this, within its deadline,
  /// only for a sender with no ordinary name.
  func whenSettled(on queue: DispatchQueue, _ action: @escaping @Sendable () -> Void)
}
