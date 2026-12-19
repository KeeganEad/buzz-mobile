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

    public func spokenLabel(mine: Bool, name: String?, text: String, media: [Attachment]) -> String {
        let sender = mine ? "You" : name ?? "Unknown sender"
        let parts = [text.trimmingCharacters(in: .whitespacesAndNewlines)] + media.map { $0.video ? "Video" : "Photo" }
        return ([sender] + parts.filter { !$0.isEmpty }).joined(separator: ", ")
    }

    public static func threadRoot(_ tags: [[String]]) -> String? {
        var root: String?
        var parent: String?
        for tag in tags where tag.count >= 4 && tag[0] == "e" {
            let id = tag[1]
            guard id.utf8.count == 64, id.allSatisfy({ $0.isASCII && $0.isHexDigit }) else { continue }
            if tag[3] == "reply" { parent = id.lowercased() }
            if tag[3] == "root" { root = id.lowercased() }
        }
        guard let parent else { return nil }
        return root ?? parent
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

/// A draft is addressed to exactly one account, conversation and optional parent.
public struct DraftAddress: Codable, Hashable, Sendable {
    public let relay: String
    public let owner: String
    public let channel: String
    public let parent: String?

    public init(relay: String, owner: String, channel: String, parent: String? = nil) {
        self.relay = relay
        self.owner = owner
        self.channel = channel
        self.parent = parent
    }

    public static func directPeers(tags: [[String]], owner: String, requested: String? = nil) -> Set<String>? {
        var members = Set(tags.compactMap { $0.count > 1 && $0[0] == "p" ? $0[1] : nil })
        guard members.remove(owner) != nil, !members.isEmpty else { return nil }
        if let requested, !members.contains(requested) { return nil }
        return members
    }

    public func tags(peers: [String], reply: MessageTarget?) -> [[String]] {
        let recipients = Set(peers.map { $0.lowercased() }).subtracting(["", owner.lowercased()])
        return [["h", channel]] + (reply?.replyTags ?? []) + recipients.sorted().map { ["p", $0] }
    }
}

public struct WatchDraft: Codable, Sendable {
    public var text: String
    private var signed: String?

    public init(_ text: String) { self.text = text }

    public var event: NostrEvent? {
        guard let signed, let json = try? JSONSerialization.jsonObject(with: Data(signed.utf8)) else { return nil }
        return NostrEvent(json: json)
    }

    /// Capture before any suspension. A matching echo can remove the stored draft during a roster read.
    public var pending: NostrEvent? {
        guard let event, event.content == text.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        return event
    }

    public mutating func refused(_ id: String, previous: NostrEvent?) {
        if pending?.id == id && previous?.id != id { signed = nil }
    }

    public static func confirmed(_ prior: NostrEvent?, shown: Set<String>, stored: WatchDraft?) -> Bool {
        guard let prior else { return false }
        return shown.contains(prior.id) || stored == nil
    }

    public static func expired(_ prior: NostrEvent, at date: Int64 = now()) -> Bool {
        prior.createdAt <= date - 900 || prior.createdAt >= date + 900
    }

    public mutating func prepare(key: WatchKey, tags: [[String]], at date: Int64 = now()) throws -> NostrEvent {
        if let previous = event, previous.content == text {
            // Never silently retarget an uncertain send after membership changes.
            guard previous.pubkey == key.pubkey, previous.tags == tags, previous.kind == 9,
                  verify(previous) else { throw DraftError.destinationChanged }
            return previous
        }
        let next = key.sign(kind: 9, tags: tags, content: text, createdAt: date)
        signed = next.json
        return next
    }

    public enum DraftError: Error { case destinationChanged }
}

/// Snapshot the retry at Done, before the delivery task can yield to a relay echo.
public struct WatchSubmission: Sendable {
    public let text: String
    public let pendingID: String?

    private let inputSession: UUID?

    public func belongs(to session: UUID) -> Bool { inputSession == session }

    public init(_ input: String, draft: WatchDraft?, session: UUID? = nil) {
        inputSession = session
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        text = trimmed
        let original = draft?.event
        pendingID = original?.content == trimmed ? original?.id : nil
    }

    /// Persist at Done, before a reconnect can retire the action sheet.
    public static func capture(_ input: String, at address: DraftAddress, session: UUID,
                               in drafts: inout [DraftAddress: WatchDraft]) -> WatchSubmission {
        let submission = WatchSubmission(input, draft: drafts[address], session: session)
        if !submission.text.isEmpty {
            drafts[address, default: WatchDraft(submission.text)].text = submission.text
        }
        return submission
    }

    public func canStart(stored: WatchDraft?, shown: Set<String>) -> Bool {
        guard let pendingID else { return true }
        // Never recreate a cleared retry or overwrite a replacement draft.
        return !shown.contains(pendingID) && stored?.event?.id == pendingID &&
            stored?.text.trimmingCharacters(in: .whitespacesAndNewlines) == text
    }
}
