import XCTest
@testable import BuzzWatchCore

final class WatchInboxTests: XCTestCase {
    private func message(_ time: Int64, _ channel: String, author: String = "peer", mention: Bool = false) -> NostrEvent {
        NostrEvent(id: String(time), pubkey: author, createdAt: time, kind: 9,
                   tags: [["h", channel]] + (mention ? [["p", "me"]] : []), content: "Text", sig: "")
    }

    func testUpdatesKeepLatestIncomingPerKnownChannel() {
        let events = [message(1, "a"), message(5, "b", author: "me"), message(2, "b"),
                      message(3, "a"), message(4, "outside")]
        XCTAssertEqual(WatchInbox.select(events, owner: "me", channels: ["a", "b"],
                                         direct: [], allActivity: false).map(\.id), ["3", "2"])
    }

    func testActivityDeduplicatesQueriesAndIncludesUntaggedDirectMessages() {
        let mention = message(2, "a", mention: true)
        let events = [message(1, "dm"), mention, message(3, "a"), message(4, "dm"),
                      mention, message(5, "a", mention: true)]
        XCTAssertEqual(WatchInbox.select(events, owner: "me", channels: ["a", "dm"],
                                         direct: ["dm"], allActivity: true).map(\.id), ["5", "4", "2"])
    }
}

final class WatchDirectMessageTests: XCTestCase {
    func testOpenResponse() throws {
        for prefix in ["response:", ""] {
            XCTAssertEqual(try RelayConnection.directChannelID(prefix + #"{"channel_id":"dm1","created":true}"#), "dm1")
        }
    }

    func testInvalidResponseCannotOpenAChannel() {
        for message in ["", "response:{}", #"{"channel_id":" "}"#, #"{"channel_id":false}"#] {
            XCTAssertThrowsError(try RelayConnection.directChannelID(message))
        }
    }
}
