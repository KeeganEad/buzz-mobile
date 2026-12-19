import Foundation

public struct MessageTarget: Hashable, Sendable {
    public let channel: String
    public let id: String
    public let author: String
    public let root: String

    public init(channel: String, id: String, author: String, root: String? = nil) {
        self.channel = channel
        self.id = id
        self.author = author
        self.root = root ?? id
    }

    public static func threadRoot(_ tags: [[String]]) -> String? {
        for marker in ["root", "reply"] {
            if let tag = tags.first(where: { $0.count >= 4 && $0[0] == "e" && $0[3] == marker }) { return tag[1] }
        }
        return nil
    }

    public var replyTags: [[String]] {
        var tags: [[String]] = []
        if root != id { tags.append(["e", root, "", "root"]) }
        return tags + [["e", id, "", "reply"]]
    }

    public var reactionTags: [[String]] { [["h", channel], ["e", id], ["p", author]] }
}

public struct QuickReactions: Codable, Sendable {
    private struct Entry: Codable, Sendable {
        var glyph: String
        var count: Int
    }
    private var entries: [Entry] = []
    public init() {}

    public mutating func record(_ glyph: String) {
        let count = entries.first { $0.glyph == glyph }?.count ?? 0
        entries.removeAll { $0.glyph == glyph }
        let index = entries.firstIndex { $0.count <= count + 1 } ?? entries.count
        entries.insert(Entry(glyph: glyph, count: count + 1), at: index)
        entries = Array(entries.prefix(24))
    }

    public func six(preferred: [String] = []) -> [String] {
        var seen = Set<String>()
        let candidates = preferred + entries.map(\.glyph) + ["👍", "❤️", "😂", "🎉", "🔥", "🙌"]
        return Array(candidates.filter { $0.count == 1 && seen.insert($0).inserted }.prefix(6))
    }
}
