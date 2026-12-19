import XCTest
@testable import BuzzWatchCore

final class MessageActionTests: XCTestCase {
    func testRankingAndPadding() {
        var recent = QuickReactions()
        for glyph in ["🐝", "🎉", "🐝", "🌱"] { recent.record(glyph) }
        XCTAssertEqual(recent.six(), ["🐝", "🌱", "🎉", "👍", "❤️", "😂"])
        XCTAssertEqual(recent.six(preferred: ["👩‍💻", "👩‍💻", "🐝", ""]), ["👩‍💻", "🐝", "🌱", "🎉", "👍", "❤️"])
    }

    func testThreadTargets() {
        let a = String(repeating: "a", count: 64)
        let b = String(repeating: "b", count: 64)
        let top = MessageTarget(channel: "c", id: a, author: "person")
        XCTAssertEqual(top.replyTags, [["e", a, "", "reply"]])
        let nested = MessageTarget(channel: "c", id: b, author: "other",
                                   root: MessageTarget.threadRoot(top.replyTags))
        XCTAssertEqual(nested.replyTags, [["e", a, "", "root"], ["e", b, "", "reply"]])
        XCTAssertEqual(MessageTarget.threadRoot(nested.replyTags.reversed()), a)
        XCTAssertEqual(nested.reactionTags, [["h", "c"], ["e", b], ["p", "other"]])
    }
}

extension MessageActionTests {
    func testLastValidMarkersAndRootOnly() {
        let a = String(repeating: "A", count: 64)
        let b = String(repeating: "b", count: 64)
        let root = ["e", a, "", "root"]
        XCTAssertNil(MessageTarget.threadRoot([root, ["e", "bad", "", "reply"]]))
        let replies = [["e", b, "", "reply"], ["e", a, "", "reply"], ["e", String(repeating: "Z", count: 64), "", "reply"]]
        XCTAssertEqual(MessageTarget.threadRoot(replies), a.lowercased())
        XCTAssertEqual(MessageTarget.threadRoot(replies + [root, ["e", b, "", "root"]]), b)
    }

    func testPersistedRetryAndRecipientScope() throws {
        let key = try WatchKey(hex: String(repeating: "0", count: 63) + "3")
        let dm = DraftAddress(relay: "r", owner: key.pubkey, channel: "c")
        let reply = DraftAddress(relay: "r", owner: key.pubkey, channel: "c", parent: "p")
        let target = MessageTarget(channel: "c", id: "p", author: "peer")
        let peers = ["PEER", "peer", key.pubkey, "second"]
        let tags = reply.tags(peers: peers, reply: target)
        XCTAssertEqual(tags, [["h", "c"], ["e", "p", "", "reply"], ["p", "peer"], ["p", "second"]])
        XCTAssertEqual(dm.tags(peers: peers, reply: nil), [["h", "c"], ["p", "peer"], ["p", "second"]])
        XCTAssertEqual(dm.tags(peers: [], reply: nil), [["h", "c"]])
        var draft = WatchDraft("hello")
        let first = try draft.prepare(key: key, tags: tags, at: 10)
        let data = try JSONEncoder().encode([reply: draft, dm: WatchDraft("other")])
        let saved = try JSONDecoder().decode([DraftAddress: WatchDraft].self, from: data)
        XCTAssertNil(saved[DraftAddress(relay: "other", owner: key.pubkey, channel: "c")])
        XCTAssertNil(saved[DraftAddress(relay: "r", owner: "other", channel: "c")])
        XCTAssertEqual(saved[dm]?.text, "other")
        var restored = try XCTUnwrap(saved[reply])
        XCTAssertEqual(try restored.prepare(key: key, tags: tags, at: 20), first)
        XCTAssertThrowsError(try restored.prepare(key: key, tags: [["h", "other"]], at: 20))
        restored.text = "edited"
        XCTAssertNotEqual(try restored.prepare(key: key, tags: tags, at: 20).id, first.id)
    }
}

extension MessageActionTests {
    func testLateEchoDuringRosterReadFinishesRetry() async throws {
        let key = try WatchKey(hex: String(repeating: "0", count: 63) + "3")
        for parent in [nil, "parent"] as [String?] {
            let address = DraftAddress(relay: "r", owner: key.pubkey, channel: "dm", parent: parent)
            var draft = WatchDraft("pending")
            let target = parent.map { MessageTarget(channel: "dm", id: $0, author: "peer") }
            let first = try draft.prepare(key: key, tags: address.tags(peers: ["peer"], reply: target), at: 100)
            var stored = [address: draft]
            let prior = stored[address]?.pending
            XCTAssertFalse(WatchDraft.confirmed(prior, shown: [], stored: stored[address]))
            // The relay echo removes the draft while the retry is suspended.
            await Task.yield()
            stored[address] = nil
            XCTAssertTrue(WatchDraft.confirmed(prior, shown: [first.id], stored: stored[address]))
            XCTAssertTrue(WatchDraft.confirmed(prior, shown: [], stored: stored[address]))
            XCTAssertFalse(WatchDraft.confirmed(nil, shown: [first.id], stored: nil))
        }
    }

    func testTimestampWindowAndEditedDraft() throws {
        let key = try WatchKey(hex: String(repeating: "0", count: 63) + "3")
        var draft = WatchDraft("old")
        let event = try draft.prepare(key: key, tags: [["h", "c"]], at: 100)
        XCTAssertFalse(WatchDraft.expired(event, at: 999))
        XCTAssertTrue(WatchDraft.expired(event, at: 1001))
        XCTAssertEqual(draft.pending?.id, event.id)
        draft.text = "edited"
        XCTAssertNil(draft.pending)
    }
}

extension MessageActionTests {
    func testProfileDMRequiresBothPeopleAndIncludesAdditionalAgents() {
        let tags = [["p", "owner"], ["p", "peer"], ["p", "agent", "bot"], ["p", "peer"]]
        XCTAssertEqual(DraftAddress.directPeers(tags: tags, owner: "owner", requested: "peer"), ["peer", "agent"])
        XCTAssertNil(DraftAddress.directPeers(tags: tags, owner: "owner", requested: "missing"))
        XCTAssertNil(DraftAddress.directPeers(tags: tags, owner: "missing", requested: "peer"))
        XCTAssertNil(DraftAddress.directPeers(tags: [["p", "owner"]], owner: "owner"))
    }
}

extension MessageActionTests {
    func testEchoBetweenDoneAndTaskEntryCannotRecreateARetry() throws {
        let key = try WatchKey(hex: String(repeating: "0", count: 63) + "3")
        for parent in [nil, "parent"] as [String?] {
            let address = DraftAddress(relay: "r", owner: key.pubkey, channel: "dm", parent: parent)
            let target = parent.map { MessageTarget(channel: "dm", id: $0, author: "peer") }
            var draft = WatchDraft("hello")
            let event = try draft.prepare(key: key, tags: address.tags(peers: ["peer"], reply: target), at: 100)
            var stored = [address: draft]
            let retry = WatchSubmission(" hello ", draft: stored[address])
            XCTAssertEqual(retry.pendingID, event.id)
            XCTAssertTrue(retry.canStart(stored: stored[address], shown: []))
            XCTAssertFalse(retry.canStart(stored: stored[address], shown: [event.id]))
            // Deliver the echo before the queued task reaches edit().
            stored[address] = nil
            XCTAssertFalse(retry.canStart(stored: stored[address], shown: [event.id]))
            XCTAssertFalse(retry.canStart(stored: stored[address], shown: []))
            XCTAssertFalse(retry.canStart(stored: WatchDraft("replacement"), shown: []))
            XCTAssertTrue(WatchSubmission("edited", draft: draft).canStart(stored: nil, shown: [event.id]))
            XCTAssertTrue(WatchSubmission("hello", draft: nil).canStart(stored: nil, shown: [event.id]))
        }
    }
}
