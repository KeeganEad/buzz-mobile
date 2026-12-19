import CryptoKit
import XCTest
@testable import BuzzWatchCore

final class WatchReviewTests: XCTestCase {
    func testStrongRequestAndExpandedWriterRoster() throws {
        let key = WatchKey.generate()
        let request = try RelayConnection.rosterRequest(relay: URL(string: "wss://relay.example/ws?old=1")!,
                                                        key: key, channel: "dm")
        XCTAssertEqual(request.url?.absoluteString, "https://relay.example/query")
        let body = try XCTUnwrap(request.httpBody)
        let filter = try XCTUnwrap((JSONSerialization.jsonObject(with: body) as? [[String: Any]])?.first)
        XCTAssertEqual(filter["consistency"] as? String, "strong")
        XCTAssertEqual(filter["#d"] as? [String], ["dm"])
        XCTAssertEqual(filter["#p"] as? [String], [key.pubkey])
        let proof = try XCTUnwrap(request.value(forHTTPHeaderField: "Authorization"))
        let data = try XCTUnwrap(Data(base64Encoded: String(proof.dropFirst(6))))
        let auth = try XCTUnwrap(NostrEvent(json: JSONSerialization.jsonObject(with: data)))
        XCTAssertTrue(verify(auth))
        XCTAssertEqual(auth.kind, 27235)
        XCTAssertEqual(auth.tag("payload"), Data(SHA256.hash(data: body)).hex)
        XCTAssertEqual(auth.tag("method"), request.httpMethod)
        XCTAssertEqual(auth.tag("u"), request.url?.absoluteString)

        let replica = [["d", "dm"], ["p", key.pubkey], ["p", "peer"]]
        let writer = WatchKey.generate().sign(kind: 39002, tags: replica + [["p", "added"]], content: "")
        let response = Data("[\(writer.json)]".utf8)
        let roster = try RelayConnection.roster(response, channel: "dm", owner: key.pubkey)
        XCTAssertNotEqual(DraftAddress.directPeers(tags: replica, owner: key.pubkey),
                          DraftAddress.directPeers(tags: roster.tags, owner: key.pubkey))
        XCTAssertThrowsError(try RelayConnection.roster(response, channel: "other", owner: key.pubkey))
        XCTAssertThrowsError(try RelayConnection.roster(response, channel: "dm", owner: "removed"))
        XCTAssertThrowsError(try RelayConnection.roster(Data("[]".utf8), channel: "dm", owner: key.pubkey))
        var tampered = writer
        tampered.tags = replica
        XCTAssertThrowsError(try RelayConnection.roster(Data("[\(tampered.json)]".utf8), channel: "dm", owner: key.pubkey))
    }

    func testRefusalsAndEchoesForMessagesAndReplies() throws {
        let key = WatchKey.generate()
        for parent in [nil, "original"] {
            let address = DraftAddress(relay: "relay", owner: key.pubkey, channel: "dm", parent: parent)
            let target = parent.map { MessageTarget(channel: "dm", id: $0, author: "peer") }
            let tags = address.tags(peers: ["peer"], reply: target)
            var draft = WatchDraft("hello")
            for time: Int64 in [1, 1000] {
                let first = try draft.prepare(key: key, tags: tags, at: time)
                draft.refused(first.id, previous: nil)
                XCTAssertNil(draft.event)
                XCTAssertEqual(draft.text, "hello")
            }
            let uncertain = try draft.prepare(key: key, tags: tags)
            draft.refused(uncertain.id, previous: uncertain)
            draft.text += " "
            XCTAssertEqual(draft.pending?.id, uncertain.id)
            let submission = WatchSubmission(draft.text, draft: draft)
            XCTAssertFalse(submission.canStart(stored: draft, shown: [uncertain.id]))
            draft.text += "there"
            XCTAssertNil(draft.pending)
            XCTAssertEqual(draft.text, "hello there")
        }
    }

    func testMembershipsCrossThousandWithTiedTimestamps() async throws {
        var offset = 0
        let rows = try await WatchInbox.memberships { cursor in
            XCTAssertEqual(cursor?.id, offset == 0 ? nil : String(offset - 1))
            let end = min(offset + 500, 1001)
            defer { offset = end }
            return (offset..<end).map { id in
                NostrEvent(id: String(id), pubkey: "relay", createdAt: 1, kind: 39002,
                           tags: [["d", String(id)]], content: "", sig: "")
            }
        }
        XCTAssertEqual(rows.count, 1001)
        XCTAssertEqual(rows.last?.tag("d"), "1000")
        XCTAssertTrue(WatchInbox.batches(rows.map(\.id)).allSatisfy { $0.count <= 128 })
    }

    func testHuddleFallbackAndOwner() {
        let id = "12345678-ab"
        var room = NostrEvent(id: "meta", pubkey: "relay", createdAt: 1, kind: 39000,
            tags: [["d", id], ["t", "stream"], ["private"], ["name", "huddle-12345678"], ["ttl", "7200"]],
            content: "", sig: "")
        XCTAssertFalse(WatchInbox.visible(room, hidden: []))
        room.tags.removeLast()
        XCTAssertTrue(WatchInbox.visible(room, hidden: []))
        var roster = room
        roster.kind = 39002
        roster.tags.append(["p", "owner", "", "owner"])
        var start = NostrEvent(id: "start", pubkey: "other", createdAt: 1, kind: 48100, tags: [],
                               content: #"{"ephemeral_channel_id":"12345678-ab"}"#, sig: "")
        XCTAssertTrue(WatchInbox.backingIDs([start], members: [id: [roster]]).isEmpty)
        start.pubkey = "owner"
        let backing = WatchInbox.backingIDs([start], members: [id: [roster]])
        XCTAssertFalse(WatchInbox.visible(room, hidden: [], backing: backing))
        room.tags.append(["public"])
        XCTAssertTrue(WatchInbox.visible(room, hidden: [], backing: backing))
    }

    func testExactMentionAndSpokenMedia() {
        let event = NostrEvent(id: "old", pubkey: "person", createdAt: 1, kind: 9,
                               tags: [["h", "chat"]], content: "", sig: "")
        XCTAssertTrue(WatchInbox.matches(event, id: "old", channel: "chat"))
        XCTAssertFalse(WatchInbox.matches(event, id: "new", channel: "chat"))
        XCTAssertFalse(WatchInbox.matches(event, id: "old", channel: "elsewhere"))
        let target = MessageTarget(channel: "chat", id: "old", author: "person")
        let photo = Attachment(url: "photo", video: false)
        XCTAssertEqual(target.spokenLabel(mine: false, name: "Sam", text: "", media: [photo]), "Sam, Photo")
        XCTAssertEqual(target.spokenLabel(mine: false, name: nil, text: "hello", media: []), "Unknown sender, hello")
    }
}

extension WatchReviewTests {
    func testReplySavedBeforeActionSessionEnds() throws {
        let address = DraftAddress(relay: "relay", owner: "me", channel: "dm", parent: "parent")
        var drafts: [DraftAddress: WatchDraft] = [:]
        let session = UUID()
        let submission = WatchSubmission.capture(" reply ", at: address, session: session, in: &drafts)
        XCTAssertTrue(submission.belongs(to: session))
        XCTAssertFalse(submission.belongs(to: UUID()))
        let saved = try JSONEncoder().encode(drafts)
        let restored = try JSONDecoder().decode([DraftAddress: WatchDraft].self, from: saved)
        XCTAssertEqual(restored[address]?.text, "reply")
        XCTAssertNil(submission.pendingID)
        XCTAssertNil(restored[DraftAddress(relay: "relay", owner: "other", channel: "dm", parent: "parent")])
    }
}

extension WatchReviewTests {
    func testUpdatesRefillDistinctConversationsAfterBusyPage() async throws {
        let busy = (0..<120).map {
            NostrEvent(id: String($0), pubkey: "peer", createdAt: Int64(200 - $0), kind: 9,
                       tags: [["h", "busy"]], content: "", sig: "")
        }
        let older = NostrEvent(id: "old", pubkey: "peer", createdAt: 1, kind: 9,
                               tags: [["h", "quiet"]], content: "", sig: "")
        let rows = try await WatchInbox.updates(channels: ["busy", "quiet"], owner: "me") { ids, cursor in
            guard let cursor else { return busy }
            XCTAssertEqual(ids, ["quiet"])
            XCTAssertEqual(cursor.id, "119")
            return [older]
        }
        XCTAssertEqual(rows.map(\.id), ["0", "old"])
    }

    func testUpdatesSkipOutgoingAndAgentOnlyPages() async throws {
        let page = (0..<120).map {
            NostrEvent(id: String($0), pubkey: $0 == 0 ? "me" : "bot", createdAt: 10, kind: 9,
                       tags: [["h", "chat"]] + ($0 == 0 ? [] : [["audience", "agents"]]), content: "", sig: "")
        }
        let rows = try await WatchInbox.updates(channels: ["chat"], owner: "me") { _, cursor in
            if cursor == nil { return page }
            return [NostrEvent(id: "older", pubkey: "peer", createdAt: 9, kind: 9,
                               tags: [["h", "chat"]], content: "", sig: "")]
        }
        XCTAssertEqual(rows.map(\.id), ["older"])
    }
}
