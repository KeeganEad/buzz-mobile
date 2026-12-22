import Foundation

/// The notification extension's reader for names the app already verified and
/// published. `begin` only enqueues one bounded file read, and isn't called when the
/// cached profile already names the sender. Delivery waits for it
/// only when the sender has no ordinary name, and never past its deadline; a read
/// that isn't finished by then is dropped.
public final class BuzzVerifiedNameStore: BuzzVerifiedNameReading, @unchecked Sendable {
  /// Proposed oldest confirmation a label may have, for maintainers to settle.
  /// Matches the presentation cache's profile freshness.
  static let maximumLabelAge: TimeInterval = 24 * 60 * 60
  /// Proposed allowance for a confirmation stamped slightly ahead of this clock.
  static let maximumClockSkew: TimeInterval = 5 * 60

  typealias Load = @Sendable (BuzzNotificationCacheScope, String) -> BuzzVerifiedNameSnapshot.Label?

  private let queue: DispatchQueue
  private let load: Load

  public convenience init(containerURL: URL) {
    self.init(
      queue: DispatchQueue(label: "xyz.block.buzz.verified-name-reader", qos: .userInitiated),
      load: Self.fileLoader(containerURL: containerURL))
  }

  init(queue: DispatchQueue, load: @escaping Load) {
    self.queue = queue
    self.load = load
  }

  /// The committed window for exactly this sign-in. A missing, unreadable or
  /// mismatched record has no label; reading never repairs or rewrites it.
  static func fileLoader(containerURL: URL) -> Load {
    let store = BuzzVerifiedNameSnapshotStore(containerURL: containerURL)
    return { scope, sender in
      guard let snapshot = try? store.snapshot(for: scope) else { return nil }
      return snapshot.windowLabel(for: sender)
    }
  }

  public func begin(scope: BuzzNotificationCacheScope, senderPubkey: String)
    -> (any BuzzVerifiedNameRead)?
  {
    guard Self.isLowerHexKey(senderPubkey) else { return nil }
    let read = Read()
    let load = self.load
    queue.async {
      guard read.start() else { return }
      read.finish(load(scope, senderPubkey))
    }
    return read
  }

  static func isEligible(_ label: BuzzVerifiedNameSnapshot.Label, at now: Date) -> Bool {
    let confirmed = TimeInterval(label.confirmedAtMilliseconds) / 1_000
    let age = now.timeIntervalSince1970 - confirmed
    return age >= -maximumClockSkew && age <= maximumLabelAge
  }

  private static func isLowerHexKey(_ value: String) -> Bool {
    value.utf8.prefix(65).count == 64
      && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
  }

  /// One delivery's attempt. The lock guards only this state, never file I/O.
  final class Read: BuzzVerifiedNameRead, @unchecked Sendable {
    private enum State {
      case queued
      case reading
      case ready(BuzzVerifiedNameSnapshot.Label?)
      case finished
    }

    private typealias Waiter = (queue: DispatchQueue, action: @Sendable () -> Void)

    private let lock = NSLock()
    private var state = State.queued
    private var waiters: [Waiter] = []

    /// Claims the queued work; false once the attempt was taken or cancelled.
    func start() -> Bool {
      lock.lock()
      defer { lock.unlock() }
      guard case .queued = state else { return false }
      state = .reading
      return true
    }

    func finish(_ label: BuzzVerifiedNameSnapshot.Label?) {
      lock.lock()
      guard case .reading = state else {
        lock.unlock()
        return
      }
      state = .ready(label)
      settle()
    }

    func takeIfReady(at now: Date) -> String? {
      lock.lock()
      let current = state
      state = .finished
      settle()
      guard case .ready(let label?) = current,
        BuzzVerifiedNameStore.isEligible(label, at: now)
      else { return nil }
      return label.name
    }

    func cancel() {
      lock.lock()
      state = .finished
      settle()
    }

    func whenSettled(on queue: DispatchQueue, _ action: @escaping @Sendable () -> Void) {
      lock.lock()
      switch state {
      case .queued, .reading:
        waiters.append((queue: queue, action: action))
        lock.unlock()
      case .ready, .finished:
        lock.unlock()
        queue.async(execute: action)
      }
    }

    /// Releases the lock, then runs each waiting action once on its own queue.
    private func settle() {
      let settled = waiters
      waiters = []
      lock.unlock()
      for waiter in settled { waiter.queue.async(execute: waiter.action) }
    }
  }
}
