import CryptoKit
import Foundation
import XCTest

@testable import BuzzPushKit

final class BuzzNotificationEnrichmentOperationTests: XCTestCase {
  func testLateProfileStartsAvatarFetchButDoesNotDeliverAgain() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let profile = try signedEvent(
      kind: 0,
      content: #"{"name":"Alice","picture":"https://images.example/avatar.png"}"#)
    let community = PushLeaseCommunity(
      id: "community", name: "Test",
      relayUrl: "wss://relay.example", pubkey: message.pubkey, policies: [],
      notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let delivered = expectation(description: "Delivered at deadline")
    delivered.assertForOverFulfill = true
    let warmed = expectation(description: "Late image saved")
    let image = Data([1, 2, 3])
    var deliveryCount = 0
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: Date.init, isCurrent: { true },
      loadAvatar: { source, receivedScope, completion in
        XCTAssertEqual(source, "https://images.example/avatar.png")
        XCTAssertEqual(receivedScope, scope)
        XCTAssertEqual(deliveryCount, 1)
        completion(.success(image))
      },
      scheduleDeadline: { queue, deadline in
        queue.async(execute: DispatchWorkItem(block: deadline))
      },
      refresh: { needsProfile, _, completion in
        XCTAssertTrue(needsProfile)
        // The deadline is already queued. This callback queues processing after it.
        completion(.profile(profile))
      },
      completion: { resolution in
        deliveryCount += 1
        XCTAssertEqual(resolution?.title, "")
        delivered.fulfill()
      })
    operation.start()
    wait(for: [delivered], timeout: 2)
    // Observe persistent state, rather than requiring the process to stay alive
    // for a specific delay after the content handler has run.
    DispatchQueue.global().async {
      for _ in 0..<200 {
        if (try? cache.avatar(scope: scope, pubkey: message.pubkey))?.data == image {
          warmed.fulfill()
          return
        }
        Thread.sleep(forTimeInterval: 0.005)
      }
    }
    wait(for: [warmed], timeout: 2)
    XCTAssertEqual(deliveryCount, 1)
  }

  func testRevocationBeforeDeadlineSuppressesPresentationAndLateWrites() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let profile = try signedEvent(kind: 0, content: #"{"name":"Alice"}"#)
    let community = PushLeaseCommunity(
      id: "community", name: "Test",
      relayUrl: "wss://relay.example", pubkey: message.pubkey, policies: [],
      notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let accessLock = NSLock()
    var current = true
    func isCurrent() -> Bool {
      accessLock.lock()
      defer { accessLock.unlock() }
      return current
    }
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope && isCurrent() })
    let delivered = expectation(description: "Revoked account has no presentation")
    delivered.assertForOverFulfill = true
    let finished = expectation(description: "Late callback processed")
    var operationQueue: DispatchQueue?
    var deadlineAction: (() -> Void)?
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: Date.init, isCurrent: isCurrent,
      scheduleDeadline: { queue, deadline in
        operationQueue = queue
        deadlineAction = deadline
      },
      refresh: { _, _, completion in
        accessLock.lock()
        current = false
        accessLock.unlock()
        if let deadlineAction {
          operationQueue?.async(execute: DispatchWorkItem(block: deadlineAction))
        }
        completion(.profile(profile))
        operationQueue?.async { finished.fulfill() }
      },
      completion: { resolution in
        XCTAssertNil(resolution)
        delivered.fulfill()
      })
    operation.start()
    wait(for: [delivered, finished], timeout: 2)
    // Inspect the old scope's disk contents with an independent reader. Revocation
    // must have prevented the late result from being persisted at all.
    let reader = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    XCTAssertNil(try reader.metadata(scope: scope, kind: 0, author: message.pubkey))
  }

  func testExpiredAvatarAtSameURLIsCheckedAndOldImageSurvivesFailure() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let source = "https://images.example/avatar.png"
    let profile = try signedEvent(
      kind: 0,
      content: #"{"name":"Alice","picture":"https://images.example/avatar.png"}"#)
    let community = PushLeaseCommunity(
      id: "community", name: "Test",
      relayUrl: "wss://relay.example", pubkey: message.pubkey, policies: [],
      notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let oldCache = BuzzNotificationCache(
      directory: root,
      now: { Date(timeIntervalSince1970: 100) }, isCurrent: { $0 == scope })
    try oldCache.save(event: profile, scope: scope)
    let oldRequest = try XCTUnwrap(
      oldCache.beginAvatarRequest(
        profileID: profile.id, pubkey: message.pubkey, scope: scope))
    let oldImage = Data([1, 2, 3])
    try oldCache.saveAvatar(
      oldImage, source: source, profileID: profile.id, requestID: oldRequest,
      pubkey: message.pubkey, scope: scope)
    let now = Date(timeIntervalSince1970: 3700)
    let cache = BuzzNotificationCache(directory: root, now: { now }, isCurrent: { $0 == scope })
    // The profile itself is fresh, but its unchanged URL must not make the old
    // decoded image permanently fresh.
    try cache.save(event: profile, scope: scope)
    let checked = expectation(description: "Same URL checked again")
    let delivered = expectation(description: "Old image retained")
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: { now }, isCurrent: { true },
      loadAvatar: { url, _, completion in
        XCTAssertEqual(url, source)
        checked.fulfill()
        completion(.failure(URLError(.notConnectedToInternet)))
      },
      refresh: { _, _, _ in XCTFail("Fresh profile must not trigger a metadata request") },
      completion: { result in
        XCTAssertEqual(result?.senderAvatarPNG, oldImage)
        delivered.fulfill()
      })
    operation.start()
    wait(for: [checked, delivered], timeout: 2)
    XCTAssertEqual(
      try cache.avatar(scope: scope, pubkey: message.pubkey)?.savedAt,
      Date(timeIntervalSince1970: 100))
  }

  func testOlderOverlappingDownloadCannotReplaceNewerImage() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let profile = try signedEvent(
      kind: 0, content: #"{"name":"Alice","picture":"https://images.example/avatar.png"}"#)
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    try cache.save(event: profile, scope: scope)
    let olderStarted = expectation(description: "Older download started")
    let newerStarted = expectation(description: "Newer download started")
    let olderFinished = expectation(description: "Older completion processed")
    let newerFinished = expectation(description: "Newer completion processed")
    var olderCallback: ((Result<Data, Error>) -> Void)?
    var newerCallback: ((Result<Data, Error>) -> Void)?
    func operation(
      started: XCTestExpectation, finished: XCTestExpectation,
      capture: @escaping (@escaping (Result<Data, Error>) -> Void) -> Void
    ) -> BuzzNotificationEnrichmentOperation {
      BuzzNotificationEnrichmentOperation(
        event: message, community: community, scope: scope,
        cache: BuzzNotificationCache(directory: root, isCurrent: { $0 == scope }),
        avatarLoader: nil, now: Date.init, isCurrent: { true },
        loadAvatar: { _, _, callback in
          capture(callback)
          started.fulfill()
        },
        scheduleDeadline: { _, _ in },
        refresh: { _, _, _ in XCTFail("Profile is fresh") },
        completion: { _ in finished.fulfill() })
    }
    let older = operation(started: olderStarted, finished: olderFinished) { olderCallback = $0 }
    older.start()
    wait(for: [olderStarted], timeout: 2)
    let newer = operation(started: newerStarted, finished: newerFinished) { newerCallback = $0 }
    newer.start()
    wait(for: [newerStarted], timeout: 2)
    try XCTUnwrap(newerCallback)(.success(Data([2])))
    wait(for: [newerFinished], timeout: 2)
    let saved = try XCTUnwrap(cache.avatar(scope: scope, pubkey: message.pubkey))
    try XCTUnwrap(olderCallback)(.success(Data([1])))
    wait(for: [olderFinished], timeout: 2)
    XCTAssertEqual(try cache.avatar(scope: scope, pubkey: message.pubkey), saved)
  }

  func testSlowChannelDoesNotBlockProfileAndAvatarAtDeadline() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello", tags: [["h", "room"]])
    let profile = try signedEvent(
      kind: 0,
      content: #"{"name":"Alice","picture":"https://images.example/avatar.png"}"#)
    let community = PushLeaseCommunity(
      id: "community", name: "Test",
      relayUrl: "wss://relay.example", pubkey: message.pubkey, policies: [],
      notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let delivered = expectation(description: "Available profile and avatar at deadline")
    let image = Data([1, 2, 3])
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: Date.init, isCurrent: { true },
      loadAvatar: { _, _, completion in completion(.success(image)) },
      refresh: { profileNeeded, channelNeeded, completion in
        XCTAssertTrue(profileNeeded)
        XCTAssertTrue(channelNeeded)
        completion(.profile(profile))
        // The channel response remains pending beyond the delivery deadline.
      },
      completion: { resolution in
        XCTAssertEqual(resolution?.title, "Alice")
        XCTAssertEqual(resolution?.senderAvatarPNG, image)
        delivered.fulfill()
      })
    operation.start()
    wait(for: [delivered], timeout: 3)
  }

  func testVerifiedNameIsTakenOnceAtDeliveryAndALateResultChangesNothing() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let profile = try signedEvent(kind: 0, content: #"{"name":"Alice"}"#)
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    try cache.save(event: profile, scope: scope)
    let read = FakeVerifiedNameRead(name: nil)
    let begun = LockedBox(0)
    let delivered = expectation(description: "Delivered without waiting for the name")
    delivered.assertForOverFulfill = true
    var titles: [String?] = []
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: Date.init, isCurrent: { true },
      scheduleDeadline: { _, _ in },
      beginVerifiedName: {
        begun.value += 1
        return read
      },
      refresh: { _, _, _ in XCTFail("Fresh profile must not trigger a metadata request") },
      completion: { resolution in
        titles.append(resolution?.title)
        delivered.fulfill()
      })
    operation.start()
    wait(for: [delivered], timeout: 2)
    read.finish(with: "Alice Verified")
    XCTAssertEqual(titles, ["Alice"])
    XCTAssertEqual(begun.value, 0, "a fresh cached name means no verified-name read begins")
    XCTAssertEqual(read.takes, 0)
  }

  func testVerifiedNameReadBeginsOnceOnlyWhenTheCacheHasNoFreshName() throws {
    let message = try signedEvent(kind: 9, content: "Hello")
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    // Cached profile content, or nil for none; the refresh answers with a named profile.
    // The clock is read after the save, so a case's age is its offset from then.
    let cases: [(name: String, cached: String?, age: TimeInterval, begins: Int)] = [
      ("fresh name", #"{"name":"Alice"}"#, 0, 0),
      ("fresh, no name", "{}", 0, 1),
      ("stale name", #"{"name":"Alice"}"#, 2 * 24 * 60 * 60, 1),
      ("no profile", nil, 0, 1),
    ]
    for testCase in cases {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
      if let cached = testCase.cached {
        try cache.save(event: try signedEvent(kind: 0, content: cached), scope: scope)
      }
      let named = try signedEvent(kind: 0, content: #"{"name":"Alice"}"#)
      let begun = LockedBox(0)
      let delivered = expectation(description: "Delivered: \(testCase.name)")
      let operation = BuzzNotificationEnrichmentOperation(
        event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
        now: { Date().addingTimeInterval(testCase.age) }, isCurrent: { true },
        scheduleDeadline: { _, _ in },
        scheduleVerifiedNameWait: { queue, action in queue.async(execute: action) },
        beginVerifiedName: {
          begun.value += 1
          return FakeVerifiedNameRead(name: nil)
        },
        refresh: { _, _, done in done(.profile(named)) },
        completion: { _ in delivered.fulfill() })
      operation.start()
      wait(for: [delivered], timeout: 2)
      XCTAssertEqual(begun.value, testCase.begins, testCase.name)
    }
  }

  func testProfileNameWinsAndAReadyVerifiedNameFillsOnlyAMissingOne() throws {
    let message = try signedEvent(kind: 9, content: "Hello")
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let expected = [
      #"{"name":"Alice"}"#: "Alice", "{}": "Alice Verified", #"{"name":"  "}"#: "Alice Verified",
    ]
    for (profileContent, expectedTitle) in expected {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
      try cache.save(event: try signedEvent(kind: 0, content: profileContent), scope: scope)
      let read = FakeVerifiedNameRead(name: "Alice Verified")
      let delivered = expectation(description: "Delivered with the verified name")
      var title: String?
      let operation = BuzzNotificationEnrichmentOperation(
        event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
        now: Date.init, isCurrent: { true },
        scheduleDeadline: { _, _ in },
        beginVerifiedName: { read },
        refresh: { _, _, _ in XCTFail("Fresh profile must not trigger a metadata request") },
        completion: { resolution in
          title = resolution?.title
          delivered.fulfill()
        })
      operation.start()
      wait(for: [delivered], timeout: 2)
      XCTAssertEqual(title, expectedTitle, "profile: \(profileContent)")
    }
  }

  func testUnnamedSenderWaitsForTheVerifiedNameRead() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    try cache.save(event: try signedEvent(kind: 0, content: "{}"), scope: scope)
    let asked = expectation(description: "The operation waits on the read")
    let read = FakeVerifiedNameRead(name: nil, onWhenSettled: { asked.fulfill() })
    let delivered = expectation(description: "Delivered once the read settled")
    delivered.assertForOverFulfill = true
    let queue = LockedBox<DispatchQueue?>(nil)
    let titles = LockedBox<[String?]>([])
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: Date.init, isCurrent: { true },
      scheduleDeadline: { operationQueue, _ in queue.value = operationQueue },
      scheduleVerifiedNameWait: { _, _ in },
      beginVerifiedName: { read },
      refresh: { _, _, _ in XCTFail("Fresh profile must not trigger a metadata request") },
      completion: { resolution in
        titles.value.append(resolution?.title)
        delivered.fulfill()
      })
    operation.start()
    wait(for: [asked], timeout: 2)
    // The operation asks for the read's result while presenting from the cache;
    // once that work has run, an unnamed sender must still be waiting.
    try XCTUnwrap(queue.value).sync {}
    XCTAssertEqual(titles.value, [])
    read.finish(with: "Alice Verified")
    wait(for: [delivered], timeout: 2)
    XCTAssertEqual(titles.value, ["Alice Verified"])
    XCTAssertEqual(read.takes, 1)
  }
  func testUnnamedSenderDeliversWithoutALabelWhenTheReadFindsNone() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    try cache.save(event: try signedEvent(kind: 0, content: "{}"), scope: scope)
    let read = FakeVerifiedNameRead(name: nil)
    let delivered = expectation(description: "Delivered when the read settled empty")
    var title: String?
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: Date.init, isCurrent: { true },
      scheduleDeadline: { _, _ in },
      beginVerifiedName: { read },
      refresh: { _, _, _ in XCTFail("Fresh profile must not trigger a metadata request") },
      completion: { resolution in
        title = resolution?.title
        delivered.fulfill()
      })
    operation.start()
    read.finishWithoutName()
    wait(for: [delivered], timeout: 2)
    XCTAssertEqual(title, "")
  }

  func testUnnamedSenderWaitsNoLongerThanTheDeadline() throws {
    for expired in ["the verified-name wait", "the deadline"] {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let message = try signedEvent(kind: 9, content: "Hello")
      let community = PushLeaseCommunity(
        id: "community", name: "Test", relayUrl: "wss://relay.example",
        pubkey: message.pubkey, policies: [], notificationSessionID: "session")
      let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
      let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
      try cache.save(event: try signedEvent(kind: 0, content: "{}"), scope: scope)
      let asked = expectation(description: "The operation waits on the read: \(expired)")
      let read = FakeVerifiedNameRead(name: nil, onWhenSettled: { asked.fulfill() })
      let delivered = expectation(description: "Delivered when \(expired) ran out")
      delivered.assertForOverFulfill = true
      let queue = LockedBox<DispatchQueue?>(nil)
      let deadline = LockedBox<(() -> Void)?>(nil)
      let verifiedNameWait = LockedBox<(() -> Void)?>(nil)
      let titles = LockedBox<[String?]>([])
      let operation = BuzzNotificationEnrichmentOperation(
        event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
        now: Date.init, isCurrent: { true },
        scheduleDeadline: { operationQueue, action in
          queue.value = operationQueue
          deadline.value = action
        },
        scheduleVerifiedNameWait: { _, action in verifiedNameWait.value = action },
        beginVerifiedName: { read },
        refresh: { _, _, _ in XCTFail("Fresh profile must not trigger a metadata request") },
        completion: { resolution in
          titles.value.append(resolution?.title)
          delivered.fulfill()
        })
      operation.start()
      wait(for: [asked], timeout: 2)
      let operationQueue = try XCTUnwrap(queue.value)
      operationQueue.sync {}
      XCTAssertEqual(titles.value, [], expired)
      let action = try XCTUnwrap(
        expired == "the deadline" ? deadline.value : verifiedNameWait.value, expired)
      operationQueue.async(execute: DispatchWorkItem(block: action))
      wait(for: [delivered], timeout: 2)
      XCTAssertEqual(titles.value, [""], expired)
      XCTAssertEqual(read.takes, 1, expired)
      XCTAssertEqual(read.cancels, 1, expired)
    }
  }

  func testStaleUnnamedProfileWithAFailedRefreshGetsNoVerifiedName() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    try cache.save(event: try signedEvent(kind: 0, content: "{}"), scope: scope)
    let read = FakeVerifiedNameRead(name: "Alice Verified")
    let delivered = expectation(description: "Delivered with the ordinary presentation")
    delivered.assertForOverFulfill = true
    var title: String?
    // Two hours on, the cached profile is stale, and the refresh fails. A later
    // refresh could still find a name, so this alert keeps the ordinary title.
    let later = Date().addingTimeInterval(2 * BuzzNotificationMetadata.freshness)
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: { later }, isCurrent: { true },
      scheduleDeadline: { _, _ in },
      beginVerifiedName: { read },
      refresh: { needsProfile, _, completion in
        XCTAssertTrue(needsProfile)
        completion(.profile(nil))
      },
      completion: { resolution in
        title = resolution?.title
        delivered.fulfill()
      })
    operation.start()
    wait(for: [delivered], timeout: 2)
    XCTAssertEqual(title, "")
  }
  func testOnlyAConfirmedMissingProfileLetsTheVerifiedNameFill() throws {
    let message = try signedEvent(kind: 9, content: "Hello")
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    // The relay saying there is no profile differs from a request that failed: an
    // unknown profile may still have a name, so it keeps the ordinary presentation.
    typealias Case = (
      name: String, result: BuzzNotificationEnrichmentOperation.RefreshResult, title: String
    )
    let cases: [Case] = [
      ("answered without a profile", .noProfile, "Alice Verified"),
      ("request failed", .profile(nil), ""),
    ]
    for testCase in cases {
      let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: root) }
      let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
      let read = FakeVerifiedNameRead(name: "Alice Verified")
      let delivered = expectation(description: "Delivered: \(testCase.name)")
      delivered.assertForOverFulfill = true
      var title: String?
      let operation = BuzzNotificationEnrichmentOperation(
        event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
        now: Date.init, isCurrent: { true },
        scheduleDeadline: { _, _ in },
        beginVerifiedName: { read },
        refresh: { needsProfile, _, completion in
          XCTAssertTrue(needsProfile)
          completion(testCase.result)
        },
        completion: { resolution in
          title = resolution?.title
          delivered.fulfill()
        })
      operation.start()
      wait(for: [delivered], timeout: 2)
      XCTAssertEqual(title, testCase.title, testCase.name)
    }
  }

  func testUnfinishedVerifiedNameDoesNotDelayDeadlineDelivery() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    let read = FakeVerifiedNameRead(name: nil)
    let delivered = expectation(description: "Delivered at the ordinary deadline")
    delivered.assertForOverFulfill = true
    var operationQueue: DispatchQueue?
    var deadlineAction: (() -> Void)?
    var title: String?
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: Date.init, isCurrent: { true },
      scheduleDeadline: { queue, deadline in
        operationQueue = queue
        deadlineAction = deadline
      },
      beginVerifiedName: { read },
      refresh: { _, _, _ in
        // The profile request stays pending; only the deadline can deliver.
        if let deadlineAction {
          operationQueue?.async(execute: DispatchWorkItem(block: deadlineAction))
        }
      },
      completion: { resolution in
        title = resolution?.title
        delivered.fulfill()
      })
    operation.start()
    wait(for: [delivered], timeout: 2)
    XCTAssertEqual(title, "")
    XCTAssertEqual(read.takes, 1)
    XCTAssertEqual(read.cancels, 1)
  }

  func testRevokedScopeDiscardsVerifiedNameWithoutTakingIt() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let message = try signedEvent(kind: 9, content: "Hello")
    // An unnamed profile, so the verified-name read begins and the revoked scope discards it.
    let profile = try signedEvent(kind: 0, content: "{}")
    let community = PushLeaseCommunity(
      id: "community", name: "Test", relayUrl: "wss://relay.example",
      pubkey: message.pubkey, policies: [], notificationSessionID: "session")
    let scope = try XCTUnwrap(BuzzNotificationCacheScope(community: community))
    let cache = BuzzNotificationCache(directory: root, isCurrent: { $0 == scope })
    try cache.save(event: profile, scope: scope)
    let read = FakeVerifiedNameRead(name: "Alice Verified")
    let delivered = expectation(description: "Revoked account has no presentation")
    let operation = BuzzNotificationEnrichmentOperation(
      event: message, community: community, scope: scope, cache: cache, avatarLoader: nil,
      now: Date.init, isCurrent: { false },
      scheduleDeadline: { _, _ in },
      beginVerifiedName: { read },
      refresh: { _, _, _ in XCTFail("Fresh profile must not trigger a metadata request") },
      completion: { resolution in
        XCTAssertNil(resolution)
        delivered.fulfill()
      })
    operation.start()
    wait(for: [delivered], timeout: 2)
    XCTAssertEqual(read.takes, 0)
    XCTAssertEqual(read.cancels, 1)
  }

  /// A value written on the operation's queues and read by the test.
  private final class LockedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value
    init(_ value: Value) { stored = value }
    var value: Value {
      get {
        lock.lock()
        defer { lock.unlock() }
        return stored
      }
      set {
        lock.lock()
        stored = newValue
        lock.unlock()
      }
    }
  }

  private func signedEvent(kind: Int, content: String, tags: [[String]] = []) throws
    -> VerifiedNostrEvent
  {
    let key = Array(repeating: UInt8(1), count: 32)
    let pubkey = VerifiedNostrEvent.hex(try NostrSchnorr.publicKey(secret: key))
    let serialization = try VerifiedNostrEvent.canonicalSerialization(
      pubkey: pubkey, createdAt: 1, kind: kind, tags: tags, content: content)
    let digest = Array(SHA256.hash(data: serialization))
    let message = digest
    var randomness = Array(repeating: UInt8(2), count: 32)
    let signature = try NostrSchnorr.sign(message: message, secret: key, auxiliaryRandomness: randomness)
    return VerifiedNostrEvent(
      id: VerifiedNostrEvent.hex(digest), pubkey: pubkey,
      createdAt: 1, kind: kind, tags: tags, content: content,
      sig: VerifiedNostrEvent.hex(signature))
  }
}
