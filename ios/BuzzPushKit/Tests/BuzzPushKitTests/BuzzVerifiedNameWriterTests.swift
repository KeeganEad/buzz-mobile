import Foundation
import Testing

@testable import BuzzPushKit

@Suite("Verified-name writer queue")
struct BuzzVerifiedNameWriterTests {
  @Test("Only a commit counts as sent; every other outcome is a failure the app retries")
  func outcomes() {
    struct Other: Error {}
    #expect(BuzzVerifiedNameWriter.outcome { true } == .committed)
    #expect(BuzzVerifiedNameWriter.outcome { false } == .notCurrent)
    let failures: [(BuzzVerifiedNameSnapshotStore.Failure, BuzzVerifiedNameWriter.Outcome)] = [
      (.invalidFrame, .rejected), (.invalidObservation, .rejected),
      (.invalidFrameMaskNotPublished, .failed), (.unreadableSnapshot, .failed),
    ]
    for (failure, outcome) in failures {
      #expect(BuzzVerifiedNameWriter.outcome { throw failure } == outcome, "\(failure)")
    }
    #expect(BuzzVerifiedNameWriter.outcome { throw Other() } == .failed)
  }

  @Test("Frames and sweeps run in order on one queue, and sign-out removes the slot")
  func serialOrder() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = try fixture.signIn()
    let queue = DispatchQueue(label: "writer-test")
    let writer = BuzzVerifiedNameWriter(
      containerURL: fixture.root, loadPrivateKey: fixture.loadKey, queue: queue)
    let outcomes = Outcomes()

    writer.apply(fixture.disabledFrame(for: scope)) { outcomes.append($0) }
    queue.sync {}
    #expect(outcomes.values == [.committed])
    #expect(try fixture.slotCount() == 1)

    // A queued sweep waits for the frame ahead of it, then sees the sign-out.
    queue.suspend()
    writer.apply(fixture.disabledFrame(for: scope)) { outcomes.append($0) }
    writer.sweep()
    try fixture.signOut()
    queue.resume()
    queue.sync {}
    #expect(outcomes.values == [.committed, .notCurrent])
    #expect(try fixture.slotCount() == 0)
  }

  @Test("A malformed body for the current sign-in is rejected; an unattributable one too")
  func rejectedFrames() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = try fixture.signIn()
    let queue = DispatchQueue(label: "writer-test")
    let writer = BuzzVerifiedNameWriter(
      containerURL: fixture.root, loadPrivateKey: fixture.loadKey, queue: queue)
    let outcomes = Outcomes()
    var malformed = fixture.disabledFrame(for: scope)
    malformed["disabled"] = NSNumber(value: 1)
    var unattributable = fixture.disabledFrame(for: scope)
    unattributable["notificationSessionId"] = "not-a-session"
    var stale = fixture.disabledFrame(for: scope)
    stale["notificationSessionId"] = UUID().uuidString
    for frame in [malformed, unattributable, stale] {
      writer.apply(frame) { outcomes.append($0) }
    }
    queue.sync {}
    #expect(outcomes.values == [.rejected, .rejected, .notCurrent])
    #expect(try fixture.slotCount() == 0)
  }

  @Test("JSON frames commit like their fields; oversized or non-object bytes are rejected")
  func encodedFrames() throws {
    let fixture = try Fixture()
    defer { fixture.remove() }
    let scope = try fixture.signIn()
    let queue = DispatchQueue(label: "writer-test")
    let writer = BuzzVerifiedNameWriter(
      containerURL: fixture.root, loadPrivateKey: fixture.loadKey, queue: queue)
    let outcomes = Outcomes()
    func encoded(_ frame: [String: Any]) throws -> Data {
      try JSONSerialization.data(withJSONObject: frame)
    }
    var malformed = fixture.disabledFrame(for: scope)
    malformed["disabled"] = NSNumber(value: 1)
    var stale = fixture.disabledFrame(for: scope)
    stale["notificationSessionId"] = UUID().uuidString
    // Valid but for its size: unknown fields are ignored, as the last frame shows.
    var oversized = fixture.disabledFrame(for: scope)
    oversized["padding"] = String(repeating: "a", count: BuzzVerifiedNameWriter.maximumFrameBytes)
    var padded = fixture.disabledFrame(for: scope)
    padded["padding"] = "a"

    for bytes in [
      Data("not json".utf8), Data("[]".utf8), try encoded(oversized), try encoded(malformed),
      try encoded(stale),
    ] {
      writer.apply(frame: bytes) { outcomes.append($0) }
    }
    queue.sync {}
    #expect(outcomes.values == [.rejected, .rejected, .rejected, .rejected, .notCurrent])
    #expect(try fixture.slotCount() == 0)

    // JSON integers, booleans and null pass the same type checks as channel values.
    writer.apply(frame: try encoded(padded)) { outcomes.append($0) }
    queue.sync {}
    #expect(outcomes.values.last == .committed)
    #expect(try fixture.slotCount() == 1)
  }

  private final class Outcomes: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [BuzzVerifiedNameWriter.Outcome] = []
    var values: [BuzzVerifiedNameWriter.Outcome] {
      lock.lock()
      defer { lock.unlock() }
      return stored
    }
    func append(_ outcome: BuzzVerifiedNameWriter.Outcome) {
      lock.lock()
      defer { lock.unlock() }
      stored.append(outcome)
    }
  }

  private struct Fixture {
    private static let key = String(repeating: "0", count: 63) + "1"
    let root: URL

    init() throws {
      root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    }

    var loadKey: @Sendable (String) -> String? { { $0 == "joined" ? Self.key : nil } }

    func signIn() throws -> BuzzNotificationCacheScope {
      let keyBytes = try #require(VerifiedNostrEvent.hexBytes(Self.key))
      let account = VerifiedNostrEvent.hex(try NostrSchnorr.publicKey(secret: keyBytes))
      let community = PushLeaseCommunity(
        id: "joined", name: "Joined", relayUrl: "wss://joined.example.org", pubkey: account,
        policies: [])
      let saved = try BuzzPushPresentationCacheStore(containerURL: root).replaceCommunities([community])
      return try #require(saved["joined"])
    }

    func signOut() throws {
      _ = try BuzzPushPresentationCacheStore(containerURL: root).replaceCommunities([])
    }

    func disabledFrame(for scope: BuzzNotificationCacheScope) -> [String: Any] {
      [
        "section": "verifiedNames", "communityId": scope.communityID, "relayUrl": scope.relayOrigin,
        "account": scope.account, "notificationSessionId": scope.sessionID,
        "discoveryOrigin": scope.relayOrigin, "authority": NSNull(), "disabled": true,
        "authorityConfirmedAt": Int64(1_797_350_000_000),
        "heads": [] as [Any], "absent": [] as [Any],
      ]
    }

    func slotCount() throws -> Int {
      let directory = BuzzVerifiedNamePublication.directoryURL(containerURL: root)
      guard FileManager.default.fileExists(atPath: directory.path) else { return 0 }
      return try FileManager.default.contentsOfDirectory(atPath: directory.path)
        .filter { $0.hasSuffix(BuzzVerifiedNamePublication.slotSuffix) }.count
    }

    func remove() { try? FileManager.default.removeItem(at: root) }
  }
}
