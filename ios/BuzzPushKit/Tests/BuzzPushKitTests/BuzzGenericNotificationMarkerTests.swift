import Foundation
import Testing

@testable import BuzzPushKit

private let receivedAt = Date(timeIntervalSince1970: 1_700_000_000)
private let apsOnly: [AnyHashable: Any] = ["aps": ["mutable-content": 1]]

/// What the system hands back for a delivered notification: the same values after
/// property-list serialization. Fails for anything `userInfo` could not hold.
private func delivered(_ userInfo: [AnyHashable: Any]) throws -> [AnyHashable: Any] {
  let data = try PropertyListSerialization.data(
    fromPropertyList: userInfo, format: .binary, options: 0)
  let decoded = try PropertyListSerialization.propertyList(from: data, format: nil)
  return try #require(decoded as? [AnyHashable: Any])
}

@Test func `Marker survives delivery for every reason and says what it waits on`() throws {
  // (marker, waits on community-a, waits on community-b, may stand for a message in
  // community-a, may stand for one in community-b)
  let cases: [(BuzzGenericNotificationMarker, Bool, Bool, Bool, Bool)] = [
    (.expired(receivedAt: receivedAt), true, true, true, true),
    (
      BuzzGenericNotificationMarker(reason: .notQueried, receivedAt: receivedAt),
      true, true, true, true
    ),
    (
      BuzzGenericNotificationMarker(
        reason: .relayFailed, receivedAt: receivedAt, waitingOn: ["community-a"]),
      true, false, true, false
    ),
    // Every community answered, so it waits on none, but one that was behind may
    // still turn up its message.
    (
      BuzzGenericNotificationMarker(reason: .nothingNew, receivedAt: receivedAt),
      false, false, true, true
    ),
  ]
  #expect(Set(cases.map(\.0.reason)) == Set(BuzzGenericNotificationMarker.Reason.allCases))
  for (marker, waitsOnA, waitsOnB, mayBeInA, mayBeInB) in cases {
    let userInfo = try delivered(BuzzGenericNotificationMarker.setting(marker, in: apsOnly))
    let decoded = BuzzGenericNotificationMarker.decodeIfPresent(from: userInfo)
    #expect(decoded == marker, "\(marker.reason)")
    #expect(decoded?.isWaiting(on: "community-a") == waitsOnA, "\(marker.reason)")
    #expect(decoded?.isWaiting(on: "community-b") == waitsOnB, "\(marker.reason)")
    #expect(decoded?.mayStandFor(messageIn: "community-a") == mayBeInA, "\(marker.reason)")
    #expect(decoded?.mayStandFor(messageIn: "community-b") == mayBeInB, "\(marker.reason)")
    #expect(userInfo["aps"] != nil)
  }

  // A sub-second arrival time is kept to the second, so a marker equals its decoded self.
  let fractional = BuzzGenericNotificationMarker.expired(
    receivedAt: receivedAt.addingTimeInterval(0.75))
  #expect(fractional == .expired(receivedAt: receivedAt))
}

@Test func `Reject a malformed marker and any other version`() throws {
  let valid: [String: Any] = [
    "version": 1, "reason": "relay_failed", "received_at": 1_700_000_000,
    "waiting_on": ["community-a"],
  ]
  let key = BuzzGenericNotificationMarker.userInfoKey
  #expect(BuzzGenericNotificationMarker.decodeIfPresent(from: [key: valid]) != nil)

  // Each row replaces fields of the valid marker; NSNull drops the field.
  let cases: [(String, [String: Any])] = [
    ("older version", ["version": 0]),
    ("newer version", ["version": 2]),
    ("version as text", ["version": "1"]),
    ("fractional version", ["version": 1.5]),
    // Once delivered, a boolean and a whole floating-point number both cast to 1.
    ("boolean version", ["version": true]),
    ("floating-point version", ["version": 1.0]),
    ("missing version", ["version": NSNull()]),
    ("unknown reason", ["reason": "unknown"]),
    ("reason of the wrong type", ["reason": 1]),
    ("missing reason", ["reason": NSNull()]),
    ("zero arrival time", ["received_at": 0]),
    ("negative arrival time", ["received_at": -1]),
    ("fractional arrival time", ["received_at": 1_700_000_000.5]),
    ("boolean arrival time", ["received_at": true]),
    ("floating-point arrival time", ["received_at": 1_700_000_000.0]),
    // Writing either again would give another second, or overflow.
    ("an arrival time past what an integer of seconds holds", ["received_at": Int.max]),
    ("an arrival time a date can't hold to the second", ["received_at": (1 << 62) + 1]),
    ("arrival time as text", ["received_at": "1700000000"]),
    ("missing arrival time", ["received_at": NSNull()]),
    ("communities of the wrong type", ["waiting_on": "community-a"]),
    ("a community of the wrong type", ["waiting_on": ["community-a", 1]]),
    ("an empty community", ["waiting_on": ["community-a", ""]]),
    ("too many communities", ["waiting_on": Array(
        repeating: "community-a", count: BuzzPushPresentationCacheStore.maximumCommunities + 1)
    ]),
    ("missing communities", ["waiting_on": NSNull()]),
    ("a failed relay with no community", ["waiting_on": [String]()]),
    ("communities without a failed relay", ["reason": "expired"]),
    ("an unknown field", ["unknown": "value"]),
  ]
  for (name, changes) in cases {
    var raw = valid
    for (field, value) in changes {
      raw[field] = value is NSNull ? nil : value
    }
    #expect(BuzzGenericNotificationMarker.decodeIfPresent(from: [key: raw]) == nil, "\(name)")
    if let userInfo = try? delivered([key: raw]) {
      #expect(BuzzGenericNotificationMarker.decodeIfPresent(from: userInfo) == nil, "\(name)")
    }
  }

  #expect(BuzzGenericNotificationMarker.decodeIfPresent(from: [key: "relay_failed"]) == nil)
  #expect(BuzzGenericNotificationMarker.decodeIfPresent(from: apsOnly) == nil)
}

@Test func `The fallback's expired marker is replaced or cleared once the outcome is known`() {
  let message = BuzzPushResolution(
    title: "Example Sender", body: "Hello", subtitle: nil, threadIdentifier: nil)
  let both = ["community-a", "community-b"]
  let cases: [(String, BuzzPushResolveOutcome, BuzzGenericNotificationMarker?)] = [
    (
      "a message is shown",
      BuzzPushResolveOutcome(
        resolution: message, eligibleCommunityIDs: both, failedCommunityIDs: ["community-b"],
        claimedMessage: true),
      nil
    ),
    (
      "a claimed message had nothing to show",
      BuzzPushResolveOutcome(
        resolution: nil, eligibleCommunityIDs: both, failedCommunityIDs: ["community-b"],
        claimedMessage: true),
      nil
    ),
    (
      "one relay was unreachable",
      BuzzPushResolveOutcome(
        resolution: nil, eligibleCommunityIDs: both, failedCommunityIDs: ["community-b"]),
      BuzzGenericNotificationMarker(
        reason: .relayFailed, receivedAt: receivedAt, waitingOn: ["community-b"])
    ),
    (
      "every relay was unreachable",
      BuzzPushResolveOutcome(
        resolution: nil, eligibleCommunityIDs: both, failedCommunityIDs: both),
      BuzzGenericNotificationMarker(reason: .relayFailed, receivedAt: receivedAt, waitingOn: both)
    ),
    (
      "every relay answered with nothing new",
      BuzzPushResolveOutcome(resolution: nil, eligibleCommunityIDs: both),
      BuzzGenericNotificationMarker(reason: .nothingNew, receivedAt: receivedAt)
    ),
    // A community whose key could not be read was not asked, so it is waited on
    // like one whose relay failed.
    (
      "one relay was unreachable and another community's key could not be read",
      BuzzPushResolveOutcome(
        resolution: nil, eligibleCommunityIDs: both, failedCommunityIDs: ["community-b"],
        deferredCommunityIDs: ["community-c"]),
      BuzzGenericNotificationMarker(
        reason: .relayFailed, receivedAt: receivedAt, waitingOn: ["community-b", "community-c"])
    ),
    (
      "every relay answered with nothing new, but another community's key could not be read",
      BuzzPushResolveOutcome(
        resolution: nil, eligibleCommunityIDs: both, deferredCommunityIDs: ["community-c"]),
      BuzzGenericNotificationMarker(
        reason: .relayFailed, receivedAt: receivedAt, waitingOn: ["community-c"])
    ),
    (
      "a claimed message had nothing to show, and another community's key could not be read",
      BuzzPushResolveOutcome(
        resolution: nil, eligibleCommunityIDs: both, deferredCommunityIDs: ["community-c"],
        claimedMessage: true),
      nil
    ),
    (
      "no community could be queried",
      BuzzPushResolveOutcome(resolution: nil),
      BuzzGenericNotificationMarker(reason: .notQueried, receivedAt: receivedAt)
    ),
    // With nothing queried the notification stands for every community, so it names
    // none. A repair works out which of them may still answer.
    (
      "no community was queried, and one's key could not be read",
      BuzzPushResolveOutcome(resolution: nil, deferredCommunityIDs: ["community-c"]),
      BuzzGenericNotificationMarker(reason: .notQueried, receivedAt: receivedAt)
    ),
  ]
  let prepared = BuzzGenericNotificationMarker.setting(
    .expired(receivedAt: receivedAt), in: apsOnly)
  #expect(
    BuzzGenericNotificationMarker.decodeIfPresent(from: prepared)
      == .expired(receivedAt: receivedAt))

  for (name, outcome, expected) in cases {
    let userInfo = BuzzGenericNotificationMarker.setting(
      BuzzGenericNotificationMarker(outcome: outcome, receivedAt: receivedAt), in: prepared)
    #expect(BuzzGenericNotificationMarker.decodeIfPresent(from: userInfo) == expected, "\(name)")
    #expect((userInfo[BuzzGenericNotificationMarker.userInfoKey] != nil) == (expected != nil))
    #expect(userInfo["aps"] != nil, "\(name)")
  }
}
