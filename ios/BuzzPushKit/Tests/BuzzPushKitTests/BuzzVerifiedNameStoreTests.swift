import CryptoKit
import Foundation
import Testing

@testable import BuzzPushKit

@Suite("Notification-side verified-name reader")
struct BuzzVerifiedNameStoreTests {
  private static let sender = String(repeating: "ab", count: 32)
  private static let confirmedAt: Int64 = 1_797_350_000_000
  private static let ready = Date(timeIntervalSince1970: TimeInterval(confirmedAt) / 1_000 + 60)

  @Test("Begin returns before any read, and an unfinished read is dropped")
  func beginDoesNotRead() throws {
    let queue = DispatchQueue(label: "reader-test")
    queue.suspend()
    let loads = Counter()
    let reader = BuzzVerifiedNameStore(queue: queue) { _, _ in
      loads.increment()
      return .init(name: "Late", confirmedAtMilliseconds: Self.confirmedAt)
    }
    let read = try #require(reader.begin(scope: Self.scope, senderPubkey: Self.sender))
    #expect(loads.value == 0, "begin must not touch storage on the caller's thread")
    #expect(read.takeIfReady(at: Self.ready) == nil)
    queue.resume()
    queue.sync {}
    #expect(loads.value == 0, "a consumed attempt must not start its queued read")
    #expect(read.takeIfReady(at: Self.ready) == nil)
  }

  @Test("A finished read yields its name exactly once")
  func readyNameOnce() throws {
    let queue = DispatchQueue(label: "reader-test")
    let matched = Counter()
    let reader = BuzzVerifiedNameStore(queue: queue) { scope, sender in
      if scope == Self.scope && sender == Self.sender { matched.increment() }
      return .init(name: "Mia Example", confirmedAtMilliseconds: Self.confirmedAt)
    }
    let read = try #require(reader.begin(scope: Self.scope, senderPubkey: Self.sender))
    queue.sync {}
    #expect(matched.value == 1, "the read uses this delivery's sign-in and sender")
    #expect(read.takeIfReady(at: Self.ready) == "Mia Example")
    #expect(read.takeIfReady(at: Self.ready) == nil)
  }

  @Test("Cancelling before the read starts skips it")
  func cancelBeforeStart() throws {
    let queue = DispatchQueue(label: "reader-test")
    queue.suspend()
    let loads = Counter()
    let reader = BuzzVerifiedNameStore(queue: queue) { _, _ in
      loads.increment()
      return .init(name: "Never", confirmedAtMilliseconds: Self.confirmedAt)
    }
    let read = try #require(reader.begin(scope: Self.scope, senderPubkey: Self.sender))
    read.cancel()
    queue.resume()
    queue.sync {}
    #expect(loads.value == 0)
    #expect(read.takeIfReady(at: Self.ready) == nil)
  }

  @Test("A result that finishes after the attempt was taken is ignored")
  func lateResult() throws {
    let queue = DispatchQueue(label: "reader-test")
    let started = DispatchSemaphore(value: 0)
    let release = DispatchSemaphore(value: 0)
    let reader = BuzzVerifiedNameStore(queue: queue) { _, _ in
      started.signal()
      release.wait()
      return .init(name: "Too Late", confirmedAtMilliseconds: Self.confirmedAt)
    }
    let read = try #require(reader.begin(scope: Self.scope, senderPubkey: Self.sender))
    started.wait()
    #expect(read.takeIfReady(at: Self.ready) == nil)
    release.signal()
    queue.sync {}
    #expect(read.takeIfReady(at: Self.ready) == nil)
  }

  @Test("Only a label confirmed within the proposed age and skew is offered")
  func freshness() {
    let label = BuzzVerifiedNameSnapshot.Label(name: "Name", confirmedAtMilliseconds: Self.confirmedAt)
    let confirmed = TimeInterval(Self.confirmedAt) / 1_000
    let age = BuzzVerifiedNameStore.maximumLabelAge
    let skew = BuzzVerifiedNameStore.maximumClockSkew
    for (offset, eligible) in [
      (0.0, true), (age, true), (age + 0.001, false), (-skew, true), (-skew - 0.001, false),
    ] {
      let now = Date(timeIntervalSince1970: confirmed + offset)
      #expect(BuzzVerifiedNameStore.isEligible(label, at: now) == eligible, "offset \(offset)")
    }
  }

  @Test("A finished but expired label is not offered")
  func expiredReadyLabel() throws {
    let queue = DispatchQueue(label: "reader-test")
    let old = Self.confirmedAt - Int64(BuzzVerifiedNameStore.maximumLabelAge * 1_000) - 61_000
    let reader = BuzzVerifiedNameStore(queue: queue) { _, _ in
      .init(name: "Old", confirmedAtMilliseconds: old)
    }
    let read = try #require(reader.begin(scope: Self.scope, senderPubkey: Self.sender))
    queue.sync {}
    #expect(read.takeIfReady(at: Self.ready) == nil)
  }

  @Test("Malformed sender keys decline without a read")
  func senderKeyShape() {
    let loads = Counter()
    let queue = DispatchQueue(label: "reader-test")
    let reader = BuzzVerifiedNameStore(queue: queue) { _, _ in
      loads.increment()
      return nil
    }
    for sender in [Self.sender.uppercased(), String(Self.sender.dropLast()), Self.sender + "0", ""] {
      #expect(reader.begin(scope: Self.scope, senderPubkey: sender) == nil)
    }
    queue.sync {}
    #expect(loads.value == 0)
  }

  @Test("A waiter runs once, when the read settles or the attempt ends")
  func whenSettledRunsOnce() throws {
    let queue = DispatchQueue(label: "reader-test")
    let callbacks = DispatchQueue(label: "reader-test-callbacks")
    let reader = BuzzVerifiedNameStore(queue: queue) { _, _ in
      .init(name: "Mia Example", confirmedAtMilliseconds: Self.confirmedAt)
    }
    queue.suspend()
    let read = try #require(reader.begin(scope: Self.scope, senderPubkey: Self.sender))
    let settled = Counter()
    read.whenSettled(on: callbacks) { settled.increment() }
    callbacks.sync {}
    #expect(settled.value == 0, "a queued read has not settled")
    queue.resume()
    queue.sync {}
    callbacks.sync {}
    #expect(settled.value == 1, "finishing the read runs the waiter")
    read.whenSettled(on: callbacks) { settled.increment() }
    callbacks.sync {}
    #expect(settled.value == 2, "a waiter added after the read settled runs at once")
    #expect(read.takeIfReady(at: Self.ready) == "Mia Example")
    callbacks.sync {}
    #expect(settled.value == 2, "taking the name runs no waiter twice")

    queue.suspend()
    let cancelled = try #require(reader.begin(scope: Self.scope, senderPubkey: Self.sender))
    let ended = Counter()
    cancelled.whenSettled(on: callbacks) { ended.increment() }
    cancelled.cancel()
    queue.resume()
    queue.sync {}
    callbacks.sync {}
    #expect(ended.value == 1, "cancelling settles the attempt once; the skipped read adds nothing")
    #expect(cancelled.takeIfReady(at: Self.ready) == nil)
  }

  @Test("The file reader returns only this sign-in's committed window")
  func committedWindowOnDisk() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let alice = String(format: "%064x", 1)
    let bob = String(format: "%064x", 2)
    let signer = try Fixture.Signer(1)
    let head = try signer.head(subject: alice, name: "Verified Alice", seconds: 100)
    let frame = try #require(BuzzVerifiedNameExport(arguments: fixture.arguments(
      fixture.primary, signer, found: Self.confirmedAt - 1_000, heads: [(head, Self.confirmedAt)])))
    try #require(try fixture.store.apply(frame, loadPrivateKey: fixture.loadKey))

    let queue = DispatchQueue(label: "reader-test")
    let reader = BuzzVerifiedNameStore(
      queue: queue, load: BuzzVerifiedNameStore.fileLoader(containerURL: fixture.root))
    let reads = [
      try #require(reader.begin(scope: fixture.primary, senderPubkey: alice)),
      try #require(reader.begin(scope: fixture.primary, senderPubkey: bob)),
      try #require(reader.begin(scope: fixture.sibling, senderPubkey: alice)),
    ]
    queue.sync {}
    #expect(reads.map { $0.takeIfReady(at: Self.ready) } == ["Verified Alice", nil, nil])

    let stale = try #require(reader.begin(scope: fixture.primary, senderPubkey: alice))
    queue.sync {}
    let expired = Date(timeIntervalSince1970: TimeInterval(Self.confirmedAt) / 1_000
      + BuzzVerifiedNameStore.maximumLabelAge + 1)
    #expect(stale.takeIfReady(at: expired) == nil)
  }

  private static let scope: BuzzNotificationCacheScope = {
    let community = PushLeaseCommunity(
      id: "reader", name: "Reader", relayUrl: "wss://reader.example.org",
      pubkey: String(repeating: "2", count: 64), policies: [])
    return BuzzNotificationCacheScope(community: community)!
  }()

  private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int {
      lock.lock()
      defer { lock.unlock() }
      return count
    }
    func increment() {
      lock.lock()
      defer { lock.unlock() }
      count += 1
    }
  }

  /// The same signed-fixture shape as the snapshot store tests.
  private struct Fixture {
    struct Signer {
      let secret: [UInt8]
      let key: String

      init(_ scalar: Int) throws {
        secret = Array(repeating: 0, count: 30) + [UInt8(scalar >> 8), UInt8(truncatingIfNeeded: scalar)]
        key = VerifiedNostrEvent.hex(try NostrSchnorr.publicKey(secret: secret))
      }

      func head(subject: String, name: String, seconds: Int) throws -> [String: Any] {
        let tags = [["d", subject], ["p", subject], ["active", "true"], ["display_name", name],
          ["username", "example"], ["issuer_label", "Example Org"], ["verified_at", "1"]]
        let encoded = try VerifiedNostrEvent.canonicalSerialization(pubkey: key,
          createdAt: seconds, kind: 30382, tags: tags, content: "")
        let digest = Array(SHA256.hash(data: encoded))
        let signature = try NostrSchnorr.sign(message: digest, secret: secret,
          auxiliaryRandomness: Array(repeating: 0, count: 32))
        return ["id": VerifiedNostrEvent.hex(digest), "pubkey": key, "created_at": seconds,
          "kind": 30382, "tags": tags, "content": "", "sig": VerifiedNostrEvent.hex(signature)]
      }
    }

    let root: URL
    let store: BuzzVerifiedNameSnapshotStore
    let primary: BuzzNotificationCacheScope
    let sibling: BuzzNotificationCacheScope
    let privateKey: String

    init() throws {
      let account = try Signer(3)
      privateKey = VerifiedNostrEvent.hex(account.secret)
      root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      store = BuzzVerifiedNameSnapshotStore(containerURL: root)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
      let communities = ["primary", "sibling"].map { id in
        PushLeaseCommunity(id: id, name: id, relayUrl: "wss://\(id).example.org",
          pubkey: account.key, policies: [])
      }
      let saved = try BuzzPushPresentationCacheStore(containerURL: root).replaceCommunities(communities)
      primary = try #require(saved["primary"])
      sibling = try #require(saved["sibling"])
    }

    func loadKey(_ id: String) -> String? { id == "primary" || id == "sibling" ? privateKey : nil }
    func remove() { try? FileManager.default.removeItem(at: root) }

    func arguments(
      _ scope: BuzzNotificationCacheScope, _ signer: Signer, found: Int64,
      heads: [([String: Any], Int64)]
    ) -> [String: Any] {
      [
        "section": "verifiedNames", "communityId": scope.communityID, "relayUrl": scope.relayOrigin,
        "account": scope.account, "notificationSessionId": scope.sessionID,
        "discoveryOrigin": scope.relayOrigin, "authority": signer.key,
        "disabled": false, "authorityConfirmedAt": found,
        "heads": heads.map { ["event": $0.0, "confirmedAt": $0.1] },
        "absent": [] as [[String: Any]],
      ]
    }
  }
}
