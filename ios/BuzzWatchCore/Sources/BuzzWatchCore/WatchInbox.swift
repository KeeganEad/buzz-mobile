import Foundation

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

    public static func visible(_ metadata: NostrEvent, hidden: Set<String>, backing: Set<String> = []) -> Bool {
        guard let id = metadata.tag("d"), metadata.tag("archived") != "true" else { return false }
        if (metadata.tag("t") ?? "stream") == "stream", !isDirect(metadata),
           metadata.tags.contains(where: { $0.first == "private" }),
           !metadata.tags.contains(where: { $0.first == "public" }) {
            if backing.contains(id) { return false }
            if id.count >= 8, metadata.tag("name") == "huddle-" + id.prefix(8),
               let ttl = Int32(metadata.tag("ttl") ?? ""), ttl > 0 { return false }
        }
        return !isDirect(metadata) || !hidden.contains(id)
    }

    public static func backingIDs(_ starts: [NostrEvent], members: [String: [NostrEvent]]) -> Set<String> {
        Set(starts.compactMap { start in
            guard start.kind == 48100,
                  let json = try? JSONSerialization.jsonObject(with: Data(start.content.utf8)) as? [String: Any],
                  let id = json["ephemeral_channel_id"] as? String, !id.isEmpty,
                  let roster = members[id]?.max(by: { $0.createdAt < $1.createdAt }),
                  roster.kind == 39002, roster.tags.contains(where: {
                      $0.count >= 4 && $0[0] == "p" && $0[1].lowercased() == start.pubkey.lowercased() && $0[3] == "owner"
                  }) else { return nil }
            return id
        })
    }

    public static func memberships(fetch: (NostrEvent?) async throws -> [NostrEvent]) async throws -> [NostrEvent] {
        var result: [NostrEvent] = []
        var seen = Set<String>()
        var cursor: NostrEvent?
        for _ in 0..<100 {
            try Task.checkCancellation()
            let batch = try await fetch(cursor)
            let fresh = batch.filter { seen.insert($0.id).inserted }
            if fresh.isEmpty { return result }
            result += fresh
            cursor = batch.last
        }
        throw URLError(.dataLengthExceedsMaximum)
    }

    public static func matches(_ event: NostrEvent, id: String, channel: String) -> Bool {
        event.id == id && event.tag("h") == channel && kinds.contains(event.kind)
    }

    public static func hidden(_ snapshots: [NostrEvent]) -> Set<String> {
        let latest = snapshots.max { $0.createdAt < $1.createdAt }
        return Set(latest?.tags.compactMap { $0.count > 1 && $0[0] == "h" ? $0[1] : nil } ?? [])
    }

    /// Count only eligible mentions, advancing the cursor over every raw page.
    public static func mentions(owner: String, channels: Set<String>, pageSize: Int = 60,
                                fetch: (NostrEvent?) async throws -> [NostrEvent]) async rethrows -> [NostrEvent] {
        var cursor: NostrEvent?
        var seen = Set<String>()
        var result: [NostrEvent] = []
        guard !channels.isEmpty else { return [] }
        for _ in 0..<100 {
            let batch = try await fetch(cursor)
            let page = batch.sorted {
                $0.createdAt == $1.createdAt ? $0.id < $1.id : $0.createdAt > $1.createdAt
            }.filter { seen.insert($0.id).inserted }
            result += select(page, owner: owner, channels: channels, direct: [], allActivity: true)
            guard batch.count >= pageSize, result.count < 30, let last = page.last else { break }
            cursor = last
        }
        return Array(result.prefix(30))
    }

    /// Once a conversation has its latest incoming row, exclude it from subsequent reads.
    public static func updates(channels: [String], owner: String,
                               fetch: ([String], NostrEvent?) async throws -> [NostrEvent]) async throws -> [NostrEvent] {
        var remaining = Set(channels)
        var rows: [NostrEvent] = []
        var cursor: NostrEvent?
        for _ in 0..<100 {
            try Task.checkCancellation()
            let page = try await fetch(remaining.sorted(), cursor)
            guard let last = page.last, last.id != cursor?.id else { break }
            let fresh = select(page, owner: owner, channels: remaining, direct: [], allActivity: false)
            rows += fresh
            remaining.subtract(fresh.compactMap { $0.tag("h") })
            if rows.count >= 30 || remaining.isEmpty || page.count < 120 { break }
            cursor = last
        }
        return Array(rows.prefix(30))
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
