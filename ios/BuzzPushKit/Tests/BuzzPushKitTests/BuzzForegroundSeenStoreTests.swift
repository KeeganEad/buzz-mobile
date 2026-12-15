import Foundation
import XCTest

@testable import BuzzPushKit

final class BuzzForegroundSeenStoreTests: XCTestCase {
  func testAnotherStoreReadsWhatTheAppRecordedAndNothingElse() throws {
    let suite = "foreground-seen-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
    var clock: TimeInterval = 1_700_000_000.9
    let now = { Date(timeIntervalSince1970: clock) }
    func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
    let app = BuzzForegroundSeenStore(defaults: defaults, now: now)
    let reader = BuzzForegroundSeenStore(defaults: defaults, now: now)

    XCTAssertEqual(reader.load(), .never)
    app.record(communityID: "a")
    app.record(communityID: "")
    let seen = reader.load()
    XCTAssertEqual(seen.seenAt, ["a": 1_700_000_000], "in whole seconds, as a marker's arrival is")
    // A notification that arrived in the same second may have come after the visit,
    // which was at .9 here, so only one from an earlier second counts as before it.
    XCTAssertTrue(seen.hasSeen("a", since: date(1_699_999_999)))
    XCTAssertFalse(seen.hasSeen("a", since: date(1_700_000_000)))
    XCTAssertFalse(seen.hasSeen("a", since: Date(timeIntervalSince1970: 1_700_000_000.95)))
    XCTAssertFalse(seen.hasSeen("a", since: date(1_700_000_001)))
    XCTAssertFalse(seen.hasSeen("b", since: date(1)))

    // A later visit moves a community forward and leaves the others alone.
    clock += 60
    app.record(communityID: "b")
    clock += 60
    app.record(communityID: "a")
    XCTAssertEqual(reader.load().seenAt, ["a": 1_700_000_120, "b": 1_700_000_060])

    // A clock that was ahead and has been set back leaves times in the future. They
    // would take over from every generic notification until the clock caught up, so
    // they are not believed.
    clock -= 30
    XCTAssertEqual(reader.load().seenAt, ["b": 1_700_000_060])
    clock += 30

    // Only the newest communities are kept.
    let limit = BuzzPushPresentationCacheStore.maximumCommunities
    for index in 0..<limit {
      clock += 1
      app.record(communityID: "community-\(index)")
    }
    XCTAssertEqual(
      Set(reader.load().seenAt.keys), Set((0..<limit).map { "community-\($0)" }))

    // Anything this store would not have written reads as never seen.
    let malformed: [Any] = [
      "a", ["a": "1700000000"], ["a": 1_700_000_000.5], ["a": ["b": 1]], [1_700_000_000],
    ]
    for value in malformed {
      defaults.set(value, forKey: BuzzForegroundSeenStore.defaultsKey)
      XCTAssertEqual(reader.load(), .never, "\(value)")
    }
    defaults.set(["a": 0, "": 5, "b": -1], forKey: BuzzForegroundSeenStore.defaultsKey)
    XCTAssertEqual(reader.load(), .never)

    // With no app group there is nowhere to keep it.
    let nowhere = BuzzForegroundSeenStore(defaults: nil, now: now)
    nowhere.record(communityID: "a")
    XCTAssertEqual(nowhere.load(), .never)
  }

  func testTheAppTakesOverOnceItHasBeenOpenInEverywhereAGenericNotificationsMessageMayBe() {
    typealias Reason = BuzzGenericNotificationMarker.Reason
    let arrived = 1_700_000_000
    // `openInApp` is when the app was last open and connected to a community, in
    // seconds after the notification arrived.
    let rows:
      [(
        name: String, reason: Reason, waitingOn: [String], configured: Set<String>,
        openInApp: [String: Int], takenOver: Bool
      )] = [
        ("open in its community since", .relayFailed, ["a"], ["a", "b"], ["a": 5], true),
        ("open in its community in the second it arrived", .relayFailed, ["a"], ["a", "b"], ["a": 0], false),
        ("open in its community in the second after it arrived", .relayFailed, ["a"], ["a", "b"], ["a": 1], true),
        ("open in both of its communities, one in the second it arrived", .relayFailed, ["a", "b"], ["a", "b"], ["a": 0, "b": 9], false),
        ("last open in its community before", .relayFailed, ["a"], ["a", "b"], ["a": -1], false),
        ("open in another community only", .relayFailed, ["a"], ["a", "b"], ["b": 5], false),
        ("never open", .relayFailed, ["a"], ["a", "b"], [:], false),
        ("open in one of its two communities", .relayFailed, ["a", "b"], ["a", "b"], ["a": 5, "b": -1], false),
        ("open in both of its communities", .relayFailed, ["a", "b"], ["a", "b"], ["a": 5, "b": 9], true),
        ("its community was removed and another has been open", .relayFailed, ["a"], ["b"], ["b": 5], true),
        ("its community was removed and nothing has been open", .relayFailed, ["a"], ["b"], ["b": -1], false),
        ("its outcome was never known and one community has been open", .expired, [], ["a", "b"], ["a": 5], false),
        ("its outcome was never known and every community has been open", .expired, [], ["a", "b"], ["a": 5, "b": 5], true),
        ("nothing was queried and one community has been open", .notQueried, [], ["a", "b"], ["b": 5], false),
        ("every relay had answered and its one community has been open", .nothingNew, [], ["a"], ["a": 5], true),
        ("every relay had answered and nothing has been open since", .nothingNew, [], ["a"], ["a": -1], false),
        // Its message may be in the other: a relay that answers may not have it yet.
        ("every relay had answered and one of two communities has been open", .nothingNew, [], ["a", "b"], ["a": 5], false),
        ("every relay had answered and one of two was last open before", .nothingNew, [], ["a", "b"], ["a": 5, "b": -1], false),
        ("every relay had answered and both communities have been open", .nothingNew, [], ["a", "b"], ["a": 5, "b": 9], true),
        ("the account snapshot can't be read", .relayFailed, ["a"], [], ["a": 5], false),
      ]
    for row in rows {
      let marker = BuzzGenericNotificationMarker(
        reason: row.reason, receivedAt: Date(timeIntervalSince1970: TimeInterval(arrived)),
        waitingOn: row.waitingOn)
      var unreadable = marker.userInfoValue
      unreadable["version"] = 2
      let delivered = [
        BuzzDeliveredNotification(
          identifier: "generic",
          userInfo: BuzzGenericNotificationMarker.setting(marker, in: ["aps": ["alert": "x"]])),
        BuzzDeliveredNotification(identifier: "message", userInfo: ["aps": ["alert": "x"]]),
        BuzzDeliveredNotification(
          identifier: "another-version",
          userInfo: [BuzzGenericNotificationMarker.userInfoKey: unreadable]),
      ]
      let seen = BuzzForegroundSeen(seenAt: row.openInApp.mapValues { arrived + $0 })
      XCTAssertEqual(
        seen.takenOver(among: delivered, configured: row.configured),
        row.takenOver ? ["generic"] : [], row.name)
    }
  }

  /// Notification Center, as the app reaches it.
  private final class NotificationCenterFake: BuzzGenericRepairCenter {
    private let lock = NSLock()
    private var entries: [BuzzDeliveredNotification] = []

    /// Identifiers of the notifications showing, in the order they arrived.
    var showing: [String] { lock.withLock { entries.map(\.identifier) } }

    func deliver(_ identifier: String, marker: BuzzGenericNotificationMarker?) {
      lock.withLock {
        entries.append(
          BuzzDeliveredNotification(
            identifier: identifier,
            userInfo: BuzzGenericNotificationMarker.setting(marker, in: ["aps": ["alert": "x"]])))
      }
    }

    func deliveredNotifications(completion: @escaping ([BuzzDeliveredNotification]) -> Void) {
      completion(lock.withLock { entries })
    }

    func removeDelivered(identifiers: [String]) {
      lock.withLock { entries.removeAll { identifiers.contains($0.identifier) } }
    }
  }

  func testGenericNotificationsGoOnceTheAppHasBeenOpenInEverywhereTheirMessageMayBe() throws {
    let suite = "foreground-handoff-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
    func community(_ id: String) -> PushLeaseCommunity {
      PushLeaseCommunity(
        id: id, name: id, relayUrl: "https://\(id).example", pubkey: "account",
        policies: [], notificationSessionID: "session")
    }
    let readable = try JSONEncoder().encode(
      PushLeaseSnapshot(communities: [community("community-a"), community("community-b")]))
    var snapshot: Data? = readable
    var clock = 1_700_000_000
    // Every read of the account snapshot, and whether it was made on the main thread,
    // where this test runs and where the app reports a visit from.
    let readsLock = NSLock()
    var snapshotReads: [Bool] = []
    let environment = BuzzNotificationEnvironment(
      loadSnapshotData: {
        readsLock.withLock {
          snapshotReads.append(Thread.isMainThread)
          return snapshot
        }
      },
      readPrivateKey: { _ in .missing }, assertionIssuer: nil, cacheRoot: nil,
      containerURL: { nil }, selectedCommunityID: { nil }, foregroundSeenDefaults: defaults,
      now: { Date(timeIntervalSince1970: TimeInterval(clock)) })
    let center = NotificationCenterFake()
    /// A generic notification arrives, five seconds after whatever came before unless
    /// `after` says otherwise.
    func generic(
      _ identifier: String, _ reason: BuzzGenericNotificationMarker.Reason,
      waitingOn: [String] = [], after seconds: Int = 5
    ) {
      clock += seconds
      center.deliver(
        identifier,
        marker: BuzzGenericNotificationMarker(
          reason: reason, receivedAt: Date(timeIntervalSince1970: TimeInterval(clock)),
          waitingOn: waitingOn))
    }
    /// The app is on screen, connected to a community's relay, ten seconds later.
    /// Returns what the hand-off removed and how often it read the account snapshot.
    func openApp(
      connectedTo communityID: String, file: StaticString = #filePath, line: UInt = #line
    ) -> (removed: [String], snapshotReads: Int) {
      clock += 10
      let readsBefore = readsLock.withLock { snapshotReads.count }
      let handedOver = expectation(description: "generic notifications handed over")
      var removed: [String] = []
      environment.makeForegroundHandoff(center: center).communitySeen(communityID) {
        removed = $0
        handedOver.fulfill()
      }
      XCTAssertEqual(
        defaults.dictionary(forKey: BuzzForegroundSeenStore.defaultsKey)?[communityID] as? Int,
        clock, "the visit is on record before the report returns", file: file, line: line)
      wait(for: [handedOver], timeout: 10)
      let reads = readsLock.withLock { Array(snapshotReads[readsBefore...]) }
      XCTAssertFalse(
        reads.contains(true), "the account snapshot was read on the main thread", file: file,
        line: line)
      return (removed, reads.count)
    }

    // No generic notification is showing, the usual case, so the snapshot isn't read.
    XCTAssertEqual(openApp(connectedTo: "community-a").snapshotReads, 0)
    center.deliver("message", marker: nil)
    XCTAssertEqual(openApp(connectedTo: "community-a").snapshotReads, 0)

    // One generic notification waits on A, another on A and B. A visit to A before
    // they arrived counts for nothing, and one to B alone settles neither.
    generic("waits-on-a", .relayFailed, waitingOn: ["community-a"])
    generic("waits-on-both", .relayFailed, waitingOn: ["community-a", "community-b"])
    XCTAssertEqual(openApp(connectedTo: "community-b").removed, [])
    XCTAssertEqual(center.showing, ["message", "waits-on-a", "waits-on-both"])
    // Once the app has been open in A too, both go, and the message stays.
    XCTAssertEqual(
      openApp(connectedTo: "community-a").removed, ["waits-on-a", "waits-on-both"])
    XCTAssertEqual(center.showing, ["message"])

    // Every relay answered a push with nothing new, so its generic notification names
    // no community. Its message may be in either: a relay that answers may not have
    // it yet. A visit to one community is not enough.
    generic("nothing-new", .nothingNew)
    XCTAssertEqual(openApp(connectedTo: "community-a").removed, [])
    XCTAssertEqual(center.showing, ["message", "nothing-new"])
    XCTAssertEqual(openApp(connectedTo: "community-b").removed, ["nothing-new"])
    XCTAssertEqual(center.showing, ["message"])

    // The app is open in A, and later in that second a push for A arrives that can't
    // reach A's relay. The visit came first, but both times are whole seconds, so it
    // must not count: a visit to B would otherwise remove A's notification.
    XCTAssertEqual(openApp(connectedTo: "community-a").removed, [])
    generic("same-second", .relayFailed, waitingOn: ["community-a"], after: 0)
    XCTAssertEqual(openApp(connectedTo: "community-b").removed, [])
    XCTAssertEqual(center.showing, ["message", "same-second"])
    XCTAssertEqual(openApp(connectedTo: "community-a").removed, ["same-second"])
    XCTAssertEqual(center.showing, ["message"])

    // Without the account snapshot the app can't tell which communities a
    // notification that names none may stand for a message in, so it removes nothing.
    generic("expired", .expired)
    snapshot = nil
    XCTAssertEqual(openApp(connectedTo: "community-a").removed, [])
    XCTAssertEqual(openApp(connectedTo: "community-b").removed, [])
    XCTAssertEqual(center.showing, ["message", "expired"])
    // The visits are still on record, so the next report, with the snapshot back,
    // removes it.
    snapshot = readable
    let handedOver = openApp(connectedTo: "community-a")
    XCTAssertEqual(handedOver.removed, ["expired"])
    XCTAssertEqual(handedOver.snapshotReads, 1)
    XCTAssertEqual(center.showing, ["message"])
  }
}
