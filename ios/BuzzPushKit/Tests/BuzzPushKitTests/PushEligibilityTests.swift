import Foundation
import XCTest
@testable import BuzzPushKit

extension BuzzPushNotificationResolverTests {
  func testOnlyEligibleMessageCanBeClaimedAcrossWakes() throws {
    var account = community()
    account.eligibilityInstallationId = String(repeating: "a", count: 32)
    let snapshot = try snapshotData([account])
    let older = try Self.signedEvent(privateKey: Self.profilePrivateKey, createdAt: Self.now - 2,
      kind: 9, tags: [["h", Self.channelID]], content: "Allowed")
    let newer = try Self.signedEvent(privateKey: Self.profilePrivateKey, createdAt: Self.now - 1,
      kind: 9, tags: [["h", Self.channelID]], content: "Muted")
    var ids = [older.id]
    var status = 200
    URLProtocolStub.handler = { request in
      if request.url?.path == "/buzz/v1/push/eligible" {
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertNotNil(request.value(forHTTPHeaderField: "Authorization"))
        return Self.response(request, status: status,
          data: try JSONEncoder().encode(["eligible_event_ids": ids]))
      }
      return Self.response(request, status: 200, data: try JSONEncoder().encode([newer, older]))
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: TimeInterval(Self.now))
    func wake(_ data: Data = snapshot) -> String? {
      resolve(makeResolver(communitiesData: data, cacheOverride:
        BuzzNotificationCache(directory: root, now: { now }, isCurrent: { _ in true }),
        now: now))?.body
    }
    // A fullwidth digit occupies three UTF-8 bytes, keeping the ID at 32 bytes.
    account.eligibilityInstallationId = String(repeating: "0", count: 29) + "\u{FF11}"
    XCTAssertNil(wake(try snapshotData([account])))
    XCTAssertEqual(wake(), "Allowed")
    ids = []
    XCTAssertNil(wake())
    ids = [newer.id, newer.id]
    XCTAssertNil(wake())
    ids = [newer.id]
    status = 404
    XCTAssertNil(wake())
    status = 503
    XCTAssertNil(wake())
    status = 200
    XCTAssertEqual(wake(), "Muted")
    XCTAssertNil(wake())
  }

  func testExpiryDuringCacheReadDoesNotWaitOrClaim() throws {
    let snapshot = try snapshotData([community()])
    let event = try Self.signedEvent(privateKey: Self.profilePrivateKey, createdAt: Self.now - 1,
      kind: 9, tags: [["h", Self.channelID]], content: "Ready")
    URLProtocolStub.handler = { request in
      Self.response(request, status: 200, data: try JSONEncoder().encode([event]))
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: TimeInterval(Self.now))
    let held = expectation(description: "reading claim history")
    let finished = expectation(description: "selection stopped")
    let release = DispatchSemaphore(value: 0)
    var first = true
    let cache = BuzzNotificationCache(directory: root, now: { now }) { _ in
      if first {
        first = false
        held.fulfill()
        _ = release.wait(timeout: .now() + 5)
      }
      return true
    }
    let resolver = makeResolver(communitiesData: snapshot, cacheOverride: cache, now: now)
    resolver.resolve { result in
      XCTAssertNil(result)
      finished.fulfill()
    }
    wait(for: [held], timeout: 2)
    let handedOff = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
      resolver.cancel()
      handedOff.signal()
    }
    XCTAssertEqual(handedOff.wait(timeout: .now() + 1), .success)
    release.signal()
    wait(for: [finished], timeout: 2)
    let next = makeResolver(communitiesData: snapshot, cacheOverride: cache, now: now)
    XCTAssertEqual(resolve(next)?.body, "Ready")
  }

  func testCancelledEligibilityDoesNotClaimAnotherCommunity() throws {
    try interruptedEligibility(cancel: true)
  }

  func testEligibilityDeadlineReleasesOtherCommunity() throws {
    try interruptedEligibility(cancel: false)
  }

  private func interruptedEligibility(cancel: Bool) throws {
    let first = community()
    var slow = community(id: "slow", relayUrl: "https://slow.example")
    slow.eligibilityInstallationId = String(repeating: "a", count: 32)
    let snapshot = try snapshotData([first, slow])
    let event = try Self.signedEvent(privateKey: Self.profilePrivateKey, createdAt: Self.now - 1,
      kind: 9, tags: [["h", Self.channelID]], content: "Ready")
    let held = expectation(description: "second community incomplete")
    let stopped = expectation(description: "transfer cancelled")
    let finished = expectation(description: "group released")
    let path = "/buzz/v1/push/eligible"
    URLProtocolStub.handler = { request in
      let data = request.url?.path == path
        ? Data("{\"eligible_event_ids\":[]}".utf8) : try JSONEncoder().encode([event])
      return Self.response(request, status: 200, data: data)
    }
    URLProtocolStub.finishLoading = { request in
      guard request.url?.path == path else { return true }
      held.fulfill()
      return false
    }
    URLProtocolStub.onStopLoading = { request in
      if request.url?.path == path { stopped.fulfill() }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    addTeardownBlock { try? FileManager.default.removeItem(at: root) }
    let now = Date(timeIntervalSince1970: TimeInterval(Self.now))
    let cache = BuzzNotificationCache(directory: root, now: { now }, isCurrent: { _ in true })
    let resolver = makeResolver(communitiesData: snapshot,
      privateKeys: [first.id: Self.privateKey, slow.id: Self.privateKey], cacheOverride: cache, now: now)
    if !cancel { resolver.eligibilityBudget = 0.25 }
    resolver.resolve { result in
      XCTAssertEqual(result?.body, cancel ? nil : "Ready")
      finished.fulfill()
    }
    wait(for: [held], timeout: 2)
    if cancel { resolver.cancel() }
    wait(for: [stopped, finished], timeout: 2)
    let next = makeResolver(communitiesData: try snapshotData([first]), cacheOverride: cache, now: now)
    XCTAssertEqual(resolve(next)?.body, cancel ? "Ready" : nil)
  }
}
