/// Updates shows one incoming message per conversation. Activity keeps each
/// mention and the latest incoming message in each direct conversation.
public enum WatchInbox {
    public static let kinds = [9, 40002, 45001, 45003]

    public static func batches(_ ids: [String]) -> [[String]] {
        stride(from: 0, to: ids.count, by: 128).map { Array(ids.dropFirst($0).prefix(128)) }
    }

    public static func isDirect(_ metadata: NostrEvent) -> Bool {
        if let type = metadata.tag("t") { return type == "dm" || type == "group_dm" }
        return metadata.tags.contains { $0.first == "hidden" }
    }

    public static func visible(_ metadata: NostrEvent, hidden: Set<String>) -> Bool {
        guard let id = metadata.tag("d"), metadata.tag("archived") != "true" else { return false }
        return !isDirect(metadata) || !hidden.contains(id)
    }

    public static func hidden(_ snapshots: [NostrEvent]) -> Set<String> {
        let latest = snapshots.max { $0.createdAt < $1.createdAt }
        return Set(latest?.tags.compactMap { $0.count > 1 && $0[0] == "h" ? $0[1] : nil } ?? [])
    }

    public static func select(_ events: [NostrEvent], owner: String, channels: Set<String>,
                              direct: Set<String>, allActivity: Bool) -> [NostrEvent] {
        var seenChannels = Set<String>()
        var seenEvents = Set<String>()
        let sorted = events.sorted {
            if $0.createdAt == $1.createdAt { return $0.id < $1.id }
            return $0.createdAt > $1.createdAt
        }
        return Array(sorted.filter { event in
            guard kinds.contains(event.kind), !event.tags.contains(where: { $0.starts(with: ["audience", "agents"]) }),
                  event.pubkey != owner, let id = event.tag("h"), channels.contains(id),
                  seenEvents.insert(event.id).inserted else { return false }
            if !allActivity || direct.contains(id) { return seenChannels.insert(id).inserted }
            let workflow = event.tags.contains(["buzz:workflow", "true"])
            return event.tags.contains {
                $0.count > 1 && $0[0] == "p" && $0[1].lowercased() == owner.lowercased()
                    && !(workflow && $0.count >= 4 && $0[3] == "owner")
            }
        }.prefix(30))
    }
}
