package xyz.block.buzz.wear.core

import kotlin.test.*

class MessageActionsTest {
    @Test fun nestedReplyPreservesRoot() {
        val event = NostrEvent("id", "author", 1L, 9, listOf(
            listOf("e", "parent", "", "reply"), listOf("e", "original", "", "root")
        ), "", "")
        val target = MessageTarget.from("room", event)
        assertEquals(listOf(listOf("e", "original", "", "root"), listOf("e", "id", "", "reply")), target.replyTags)
        assertEquals(listOf(listOf("h", "room"), listOf("e", "id"), listOf("p", "author")), target.reactionTags)
        assertEquals(listOf(listOf("e", "id", "", "reply")), MessageTarget("room", "id", "author").replyTags)
    }

    @Test fun recentBreaksTies() {
        var quick = QuickReactions(emptyMap())
        for (glyph in listOf("❤️", "❤️", "👍", "🐝")) quick = QuickReactions(quick.record(glyph))
        assertEquals(listOf("❤️", "🐝", "👍", "😂", "🎉", "🔥"), quick.six())
    }

    @Test fun directResponse() {
        assertEquals("abc", directChannel("""response:{"channel_id":"abc"}"""))
        assertFails { directChannel("""{"channel_id":""}""") }
        assertFails { directChannel("""{"channel_id":1}""") }
    }
}
