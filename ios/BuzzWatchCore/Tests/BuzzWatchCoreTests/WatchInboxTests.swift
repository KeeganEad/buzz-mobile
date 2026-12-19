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

extension WatchInboxTests {
    func testQuietMessagesAndWorkflowAttribution() {
        var quiet = message(3, "dm", mention: true)
        quiet.tags.append(["audience", "agents"])
        var workflow = message(4, "c")
        workflow.tags += [["buzz:workflow", "true"], ["p", "me", "", "owner"]]
        var forum = message(2, "f")
        forum.kind = 45001
        forum.tags.append(["p", "ME"])
        let events = [quiet, workflow, forum, message(1, "dm")]
        XCTAssertEqual(WatchInbox.select(events, owner: "me", channels: ["dm", "c", "f"],
                                        direct: ["dm"], allActivity: true).map(\.id), ["2", "1"])
        XCTAssertEqual(WatchInbox.select(events, owner: "me", channels: ["dm", "c", "f"],
                                        direct: ["dm"], allActivity: false).map(\.id), ["4", "2", "1"])
    }

    func testBatchesAndLatestVisibility() {
        let ids = (0..<257).map(String.init)
        let batches = WatchInbox.batches(ids)
        XCTAssertEqual(batches.map(\.count), [128, 128, 1])
        XCTAssertEqual(batches.flatMap { $0 }, ids)
        XCTAssertTrue(WatchInbox.batches([]).isEmpty)
        XCTAssertEqual(WatchInbox.hidden([message(2, "hidden"), message(1, "visible")]), ["hidden"])
    }

    func testDisconnectedQueryIsNotEmptyHistory() async throws {
        let key = try WatchKey(hex: String(repeating: "0", count: 63) + "3")
        let relay = RelayConnection(relayURL: URL(string: "wss://example.invalid")!, key: key)
        do {
            _ = try await relay.completeQuery(Filter(kinds: WatchInbox.kinds))
            XCTFail("No EOSE received")
        } catch { XCTAssertTrue(error is URLError) }
    }
}

extension WatchInboxTests {
    func testVisibilityForLegacyAndExplicitTypes() {
        var meta = message(1, "unused")
        meta.tags = [["d", "a"], ["hidden"]]
        XCTAssertFalse(WatchInbox.visible(meta, hidden: ["a"]))
        meta.tags.append(["t", "stream"])
        XCTAssertTrue(WatchInbox.visible(meta, hidden: ["a"]))
        meta.tags = [["d", "a"], ["t", "dm"]]
        XCTAssertFalse(WatchInbox.visible(meta, hidden: ["a"]))
        meta.tags.append(["archived", "true"])
        XCTAssertFalse(WatchInbox.visible(meta, hidden: []))
    }
}

extension WatchInboxTests {
    func testQuietPageRefillsAcrossSameSecondBoundary() async {
        let quiet = (0..<120).map { index -> NostrEvent in
            var event = message(10, "busy")
            event.id = String(format: "%03d", index)
            event.tags.append(["audience", "agents"])
            return event
        }
        var dm = message(10, "dm")
        dm.id = "120"
        var reads = 0
        let visible = await WatchInbox.visiblePage(limit: 120) { cursor in
            reads += 1
            guard let cursor else { return quiet.reversed().map { $0 } }
            let request = Filter(kinds: WatchInbox.kinds).before(cursor)
            XCTAssertEqual(request.fields["until"] as? Int64, 10)
            XCTAssertEqual(request.fields["before_id"] as? String, "119")
            return [dm]
        }
        XCTAssertEqual(reads, 2)
        XCTAssertEqual(visible.map(\.id), ["120"])
    }

    func testQuietRefillBound() async {
        var reads = 0
        let visible = await WatchInbox.visiblePage(limit: 1) { _ in
            reads += 1
            var event = message(Int64(10 - reads), "busy")
            event.tags.append(["audience", "agents"])
            return [event]
        }
        XCTAssertEqual(reads, 4)
        XCTAssertTrue(visible.isEmpty)
    }
}
