/// Updates shows one incoming message per conversation. Activity keeps each
/// mention and the latest incoming message in each direct conversation.
public enum WatchInbox {
    public static func select(_ events: [NostrEvent], owner: String, channels: Set<String>,
                              direct: Set<String>, allActivity: Bool) -> [NostrEvent] {
        var seenChannels = Set<String>()
        var seenEvents = Set<String>()
        let sorted = events.sorted {
            if $0.createdAt == $1.createdAt { return $0.id < $1.id }
            return $0.createdAt > $1.createdAt
        }
        return Array(sorted.filter { event in
            guard event.pubkey != owner, let id = event.tag("h"), channels.contains(id),
                  seenEvents.insert(event.id).inserted else { return false }
            if !allActivity || direct.contains(id) { return seenChannels.insert(id).inserted }
            return event.tags.contains { $0.count > 1 && $0[0] == "p" && $0[1] == owner }
        }.prefix(30))
    }
}
