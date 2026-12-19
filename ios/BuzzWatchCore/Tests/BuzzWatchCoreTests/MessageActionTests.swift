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
        let top = MessageTarget(channel: "c", id: "a", author: "person")
        XCTAssertEqual(top.replyTags, [["e", "a", "", "reply"]])
        let nested = MessageTarget(channel: "c", id: "b", author: "other",
                                   root: MessageTarget.threadRoot(top.replyTags))
        XCTAssertEqual(nested.replyTags, [["e", "a", "", "root"], ["e", "b", "", "reply"]])
        XCTAssertEqual(MessageTarget.threadRoot(nested.replyTags.reversed()), "a")
        XCTAssertEqual(nested.reactionTags, [["h", "c"], ["e", "b"], ["p", "other"]])
    }
}
