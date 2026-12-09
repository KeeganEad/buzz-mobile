import Foundation
import XCTest

@testable import BuzzPushKit

final class BuzzForegroundSeenStoreTests: XCTestCase {
  func testTheExtensionReadsWhatTheAppRecordedAndNothingElse() throws {
    let suite = "foreground-seen-\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
    var clock: TimeInterval = 1_700_000_000.9
    let now = { Date(timeIntervalSince1970: clock) }
    func date(_ seconds: Int) -> Date { Date(timeIntervalSince1970: TimeInterval(seconds)) }
    let app = BuzzForegroundSeenStore(defaults: defaults, now: now)
    let appExtension = BuzzForegroundSeenStore(defaults: defaults, now: now)

    XCTAssertEqual(appExtension.load(), .never)
    app.record(communityID: "a")
    app.record(communityID: "")
    let seen = appExtension.load()
    XCTAssertEqual(seen.seenAt, ["a": 1_700_000_000], "in whole seconds, as a marker's arrival is")
    // A notification that arrived in the same second counts as before the visit, and
    // so does a message stamped with it.
    XCTAssertTrue(seen.hasSeen("a", since: date(1_700_000_000)))
    XCTAssertFalse(seen.hasSeen("a", since: date(1_700_000_001)))
    XCTAssertFalse(seen.hasSeen("b", since: date(1)))
    XCTAssertTrue(seen.hasSeen(messageCreatedAt: 1_700_000_000, in: "a"))
    XCTAssertFalse(seen.hasSeen(messageCreatedAt: 1_700_000_001, in: "a"))
    XCTAssertFalse(seen.hasSeen(messageCreatedAt: 1, in: "b"))

    // A later visit moves a community forward and leaves the others alone.
    clock += 60
    app.record(communityID: "b")
    clock += 60
    app.record(communityID: "a")
    XCTAssertEqual(appExtension.load().seenAt, ["a": 1_700_000_120, "b": 1_700_000_060])

    // A clock that was ahead and has been set back leaves times in the future. They
    // would hide every message until the clock caught up, so they are not believed.
    clock -= 30
    XCTAssertEqual(appExtension.load().seenAt, ["b": 1_700_000_060])
    clock += 30

    // Only the newest communities are kept.
    let limit = BuzzPushPresentationCacheStore.maximumCommunities
    for index in 0..<limit {
      clock += 1
      app.record(communityID: "community-\(index)")
    }
    XCTAssertEqual(
      Set(appExtension.load().seenAt.keys), Set((0..<limit).map { "community-\($0)" }))

    // Anything this store would not have written reads as never seen.
    let malformed: [Any] = [
      "a", ["a": "1700000000"], ["a": 1_700_000_000.5], ["a": ["b": 1]], [1_700_000_000],
    ]
    for value in malformed {
      defaults.set(value, forKey: BuzzForegroundSeenStore.defaultsKey)
      XCTAssertEqual(appExtension.load(), .never, "\(value)")
    }
    defaults.set(["a": 0, "": 5, "b": -1], forKey: BuzzForegroundSeenStore.defaultsKey)
    XCTAssertEqual(appExtension.load(), .never)

    // With no app group there is nowhere to keep it.
    let nowhere = BuzzForegroundSeenStore(defaults: nil, now: now)
    nowhere.record(communityID: "a")
    XCTAssertEqual(nowhere.load(), .never)
  }

  func testTheAppTakesOverOnceItHasBeenOpenInEverythingAGenericNotificationWaitsOn() {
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
        ("open in its community in the second it arrived", .relayFailed, ["a"], ["a", "b"], ["a": 0], true),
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
        ("it waited on nothing and a community has been open", .nothingNew, [], ["a"], ["a": 5], true),
        ("it waited on nothing and nothing has been open since", .nothingNew, [], ["a"], ["a": -1], false),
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
}
