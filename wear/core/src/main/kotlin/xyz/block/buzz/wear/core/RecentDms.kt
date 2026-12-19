package xyz.block.buzz.wear.core

/** Query newest messages in the remaining one-to-one rooms, including our own.
 * Excluding rooms already seen keeps one busy DM from filling every page.
 */
fun recentDmIds(peers: Map<String, String>, query: (List<String>) -> List<NostrEvent>): List<String> {
    val remaining = peers.keys.toMutableSet()
    val selected = linkedMapOf<String, String>()
    while (remaining.isNotEmpty() && selected.size < 6) {
        val before = remaining.size
        for (event in query(remaining.toList()).sortedByDescending { it.createdAt }) {
            if (event.kind != 9) continue
            val room = event.tags.firstOrNull { it.firstOrNull() == "h" }?.getOrNull(1) ?: continue
            if (!remaining.remove(room)) continue
            selected.putIfAbsent(peers.getValue(room), room)
            if (selected.size == 6) break
        }
        if (remaining.size == before) break
    }
    return selected.values.toList()
}
