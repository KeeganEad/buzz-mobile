import Foundation

@testable import BuzzPushKit

/// One notification's verified-name read, answered from memory. A read made with a
/// name has already settled; one made with nil is still reading until it finishes.
final class FakeVerifiedNameRead: BuzzVerifiedNameRead, @unchecked Sendable {
  private let lock = NSLock()
  private var name: String?
  private var settled: Bool
  private var cancelled = false
  private var takeCount = 0
  private var cancelCount = 0
  private var waiters: [(queue: DispatchQueue, action: @Sendable () -> Void)] = []
  private let onWhenSettled: (@Sendable () -> Void)?

  /// `onWhenSettled` runs each time a caller asks to be told when the read settles.
  init(name: String?, onWhenSettled: (@Sendable () -> Void)? = nil) {
    self.name = name
    settled = name != nil
    self.onWhenSettled = onWhenSettled
  }

  /// Simulates the read finishing, possibly after delivery.
  func finish(with name: String) {
    lock.lock()
    self.name = name
    settle()
  }

  /// Simulates a read that found no name for the sender.
  func finishWithoutName() {
    lock.lock()
    settle()
  }

  func whenSettled(on queue: DispatchQueue, _ action: @escaping @Sendable () -> Void) {
    onWhenSettled?()
    lock.lock()
    guard settled else {
      waiters.append((queue: queue, action: action))
      lock.unlock()
      return
    }
    lock.unlock()
    queue.async(execute: action)
  }

  /// Marks the read settled, releases the lock, then runs each waiter once.
  private func settle() {
    settled = true
    let ready = waiters
    waiters = []
    lock.unlock()
    for waiter in ready { waiter.queue.async(execute: waiter.action) }
  }

  var takes: Int {
    lock.lock()
    defer { lock.unlock() }
    return takeCount
  }

  var cancels: Int {
    lock.lock()
    defer { lock.unlock() }
    return cancelCount
  }

  func takeIfReady(at now: Date) -> String? {
    lock.lock()
    takeCount += 1
    let taken = cancelled ? nil : name
    settle()
    return taken
  }

  func cancel() {
    lock.lock()
    cancelled = true
    cancelCount += 1
    settle()
  }
}

/// Records every read it begins.
final class FakeVerifiedNames: BuzzVerifiedNameReading, @unchecked Sendable {
  private let lock = NSLock()
  private let makeRead: (BuzzNotificationCacheScope, String) -> FakeVerifiedNameRead?
  private var begun: [(scope: BuzzNotificationCacheScope, sender: String)] = []
  private var started: [FakeVerifiedNameRead] = []

  init(_ makeRead: @escaping (BuzzNotificationCacheScope, String) -> FakeVerifiedNameRead?) {
    self.makeRead = makeRead
  }

  /// Every read answers with `name`, or isn't ready when `name` is nil.
  convenience init(name: String?) {
    self.init { _, _ in FakeVerifiedNameRead(name: name) }
  }

  var begins: [(scope: BuzzNotificationCacheScope, sender: String)] {
    lock.lock()
    defer { lock.unlock() }
    return begun
  }

  var reads: [FakeVerifiedNameRead] {
    lock.lock()
    defer { lock.unlock() }
    return started
  }

  func begin(scope: BuzzNotificationCacheScope, senderPubkey: String)
    -> (any BuzzVerifiedNameRead)?
  {
    let read = makeRead(scope, senderPubkey)
    lock.lock()
    begun.append((scope: scope, sender: senderPubkey))
    if let read { started.append(read) }
    lock.unlock()
    return read
  }
}
