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
