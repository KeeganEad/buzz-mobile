package xyz.block.buzz.wear.core

import org.json.JSONObject

data class MessageTarget(val channel: String, val id: String, val author: String, val root: String = id) {
    val reactionTags get() = listOf(listOf("h", channel), listOf("e", id), listOf("p", author))
    val replyTags get() = buildList {
        if (root != id) add(listOf("e", root, "", "root"))
        add(listOf("e", id, "", "reply"))
    }

    companion object {
        fun from(channel: String, event: NostrEvent): MessageTarget {
            val root = listOf("root", "reply").firstNotNullOfOrNull { marker ->
                event.tags.firstOrNull { it.firstOrNull() == "e" && it.getOrNull(3) == marker }?.get(1)
            }
            return MessageTarget(channel, event.id, event.pubkey, root ?: event.id)
        }
    }
}

internal fun directChannel(response: String): String =
    (JSONObject(response.removePrefix("response:")).get("channel_id") as? String)
        ?.takeIf { it.isNotBlank() } ?: error("Missing direct conversation ID")

class QuickReactions(private val counts: Map<String, Int>) {
    fun six() = (counts.keys + listOf("👍", "❤️", "😂", "🎉", "🔥", "🙌")).take(6)
    fun record(glyph: String): Map<String, Int> =
        (linkedMapOf(glyph to (counts.getOrDefault(glyph, 0) + 1)) + counts.filterKeys { it != glyph })
            .entries.sortedByDescending { it.value }.take(24).associate { it.toPair() }
}
