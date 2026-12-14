import XCTest
@testable import BuzzPushKit

final class BuzzHomeVoiceNotificationTests: XCTestCase {
  func testForegroundTurnAndDelayedTopLevelReply() {
    let now = Date(timeIntervalSince1970: 100)
    let event = BuzzPushNavigationTarget(eventID: "answer", communityID: "mesh", channelID: "dm")
    func matches(_ accepted: String?, _ reference: [String: String], target: BuzzPushNavigationTarget? = nil, time: Date? = nil) -> Bool {
      BuzzHomeVoiceNotification(communityID: "mesh", channelID: "dm", sender: "bee", acceptedReply: accepted,
        observeDirect: true, expires: now.addingTimeInterval(120)).matches(target ?? event, reference: reference, requestID: "question", now: time ?? now)
    }
    XCTAssertTrue(matches(nil, ["sender": "bee"]))
    XCTAssertTrue(matches("answer", ["sender": "bee"]))
    XCTAssertFalse(matches("different", ["sender": "bee"]))
    XCTAssertFalse(matches(nil, ["sender": "bee", "parent": "other question"]))
    XCTAssertFalse(matches(nil, ["sender": "other"]))
    XCTAssertFalse(matches(nil, ["sender": "bee"], target: .init(eventID: "answer", communityID: "other", channelID: "dm")))
    XCTAssertFalse(matches("answer", ["sender": "bee"], time: now.addingTimeInterval(121)))
  }
}
