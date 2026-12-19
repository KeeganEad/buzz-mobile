import BuzzWatchCore
import Foundation
import SwiftUI

/// Something to pick from a list: a community, a channel or an agent.
struct Choice: Identifiable, Hashable {
    let id: String
    let name: String
    var picture: String?
    var direct = false
    var participantCount = 0
    var directPeer: String?
    var channelIcon: BuzzIcon?
}

/// One message in the conversation.
struct Line: Identifiable {
    let target: MessageTarget
    let id: String
    let mine: Bool
    let text: String
    let styled: AttributedString
    let media: [Attachment]
}

enum ConnectionStatus: Equatable {
    case notPaired, connecting, connected, disconnected
    case failed(String)
}

/// Everything the screens show, and the one relay connection behind it.
@MainActor
final class WatchModel: ObservableObject {
    @Published var status = ConnectionStatus.notPaired
    @Published var lines: [Line] = []
    @Published var communities: [Choice] = []
    @Published var community: Choice?
    @Published var channels: [Choice] = []
    @Published var channel: Choice?
    @Published var participants: [Choice] = []
    @Published var agents: [Choice] = []
    @Published var agent: Choice?
    @Published var busy: String?
    @Published private(set) var media: MediaFetcher?

    private var pairing: Pairing?
    private var connection: RelayConnection?
    private var me = ""
    private var subscription: String?
    private var shown = Set<String>()
    private var working: [String: Date] = [:]
    private var expiry: Task<Void, Never>?
    /// Bumped on every (re)connect, so work started for an earlier one is dropped.
    private var generation = 0
    /// Bumped each time a channel is opened, so a slower earlier choice cannot win.
    private var opening = 0
    private var retry: Task<Void, Never>?
    private var failures = 0
    /// Whether the app is in front; it does not reconnect on its own otherwise.
    var active = true

    func start() {
        PairingReceiver.shared.onPaired = { [weak self] in self?.reconnect() }
        PairingReceiver.shared.start()
        #if DEBUG && targetEnvironment(simulator)
        // For trying the app in a simulator with no phone: a pairing passed in
        // the environment (`SIMCTL_CHILD_BUZZ_WATCH_PAIR` with `simctl launch`).
        if let json = ProcessInfo.processInfo.environment["BUZZ_WATCH_PAIR"],
           let message = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] {
            let (pairings, active) = Pairing.parse(message: message, allowInsecure: true)
            if !pairings.isEmpty { _ = PairingStore.save(pairings, active: active) }
        }
        #endif
        reconnect()
    }

    /// Called when the app comes back to the front.
    func resume() {
        active = true
        guard connection == nil else { return }
        switch status {
        case .disconnected, .failed: reconnect()
        default: break
        }
    }

    func reconnect() {
        let all = PairingStore.loadAll()
        guard let paired = PairingStore.load(), let url = URL(string: paired.relay), let key = try? WatchKey(hex: paired.secret) else {
            status = .notPaired
            return
        }
        retry?.cancel()
        generation += 1
        let attempt = generation
        let old = connection
        connection = nil
        subscription = nil
        if me != key.pubkey || pairing?.relay != paired.relay {
            drafts.removeAll()
            deliveryError = nil
            working.removeAll()
            refreshBusy()
            channel = nil
            channels = []
            participants = []
            lines = []
            agents = []
            agent = nil
            opening += 1
        }
        pairing = paired
        communities = all.map { Choice(id: $0.relay, name: $0.name) }
        community = Choice(id: paired.relay, name: paired.name)
        status = .connecting
        me = key.pubkey
        media = MediaFetcher(relayURL: url, key: key)
        Task { [self] in
            await old?.close()
            let relay = RelayConnection(relayURL: url, key: key) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self, self.generation == attempt else { return }
                    self.connection = nil
                    self.status = .disconnected
                    self.retryLater()
                }
            }
            do {
                try await relay.connect()
                guard generation == attempt else { return await relay.close() }
                connection = relay
                failures = 0
                let found = await myChannels(relay)
                guard generation == attempt, connection === relay else { return }
                let stored = PairingStore.channel(for: paired.relay)
                channels = found
                status = .connected
                if let first = found.first(where: { $0.id == stored }) {
                    await load(relay, first, attempt)
                }
            } catch {
                await relay.close()
                guard generation == attempt else { return }
                status = .failed(error.localizedDescription)
                retryLater()
            }
        }
    }

    /// Try again shortly, waiting longer each time, while the app is in front.
    private func retryLater() {
        retry?.cancel()
        failures += 1
        let wait = UInt64(min(30, 1 << min(failures, 5))) * 1_000_000_000
        retry = Task { [weak self] in
            try? await Task.sleep(nanoseconds: wait)
            guard !Task.isCancelled, let self, self.active, self.connection == nil else { return }
            self.reconnect()
        }
    }

    /// The channels this identity is a member of, by name.
    private func myChannels(_ relay: RelayConnection) async -> [Choice] {
        let memberships = await relay.query(Filter(kinds: [39002]).tag("p", [me]).limit(1000), timeout: 30)
        let members = Dictionary(grouping: memberships) { $0.tag("d") ?? "" }
        let ids = members.keys.filter { !$0.isEmpty }
        if ids.isEmpty { return [] }
        let metadata = await relay.query(Filter(kinds: [39000]).tag("d", ids).limit(ids.count), timeout: 20)
        let dms = metadata.filter { $0.tag("t") == "dm" || $0.tag("t") == "group_dm" }
        var peers: [String: [String]] = [:]
        for dm in dms {
            guard let id = dm.tag("d") else { continue }
            let tags = members[id]?.max(by: { $0.createdAt < $1.createdAt })?.tags ?? dm.tags
            peers[id] = tags.filter { $0.count > 1 && $0[0] == "p" && $0[1] != me }.map { $0[1] }
        }
        let keys = Array(Set(peers.values.flatMap { $0 }))
        var labels: [String: String] = [:]
        var pictures: [String: String] = [:]
        if !keys.isEmpty {
            for profile in await relay.query(Filter(kinds: [0]).authors(keys).limit(keys.count)) {
                let identity = Self.profile(profile)
                labels[profile.pubkey] = identity.name
                pictures[profile.pubkey] = identity.picture
            }
        }
        return Dictionary(grouping: metadata) { $0.tag("d") ?? "" }
            .compactMap { id, versions -> Choice? in
                guard !id.isEmpty, let latest = versions.max(by: { $0.createdAt < $1.createdAt }) else { return nil }
                var name = (latest.tag("name") ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                if let others = peers[id], !others.isEmpty {
                    let generic = ["", "dm", "direct message", "direct messages"].contains(name.lowercased()) || name.lowercased().hasPrefix("group dm")
                    if generic || others.count == 1 {
                        name = others.prefix(3).map { labels[$0] ?? String($0.prefix(8)) + "…" }.joined(separator: ", ")
                        if others.count > 3 { name += " +\(others.count - 3)" }
                    }
                }
                let participants = peers[id] ?? []
                let solo = latest.tag("t") == "stream" && latest.tags.contains { $0.starts(with: ["t", "buzz.solo"]) }
                let locked = latest.tags.contains { $0.first == "private" } && !latest.tags.contains { $0.first == "public" }
                let icon: BuzzIcon = solo ? .messageCircle : locked ? .lock : .hash
                return Choice(id: id, name: name.isEmpty ? String(id.prefix(8)) : name,
                              picture: participants.count == 1 ? pictures[participants[0]] : nil,
                              direct: peers[id] != nil, participantCount: participants.count,
                              directPeer: latest.tag("t") == "dm" && participants.count == 1 ? participants[0] : nil,
                              channelIcon: peers[id] == nil ? icon : nil)
            }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
    }

    struct Update: Identifiable {
        let id: String
        let channel: Choice
        let author: Choice
        let preview: String
        let date: Date
    }

    func inbox(allActivity: Bool) async -> [Update] {
        guard let relay = connection else { return [] }
        guard !channels.isEmpty else { return [] }
        let directory = Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0) })
        let events: [NostrEvent]
        if allActivity {
            // DMs may omit recipient tags. Query those conversations separately.
            let filter = Filter(kinds: [9, 40002, 45001, 45003])
            let direct = channels.filter(\.direct).map(\.id)
            let addressed = await relay.query(filter.tag("p", [me]).limit(60))
            guard connection === relay, !Task.isCancelled else { return [] }
            let messages = direct.isEmpty ? [] : await relay.query(filter.tag("h", direct).limit(60))
            events = addressed + messages
        } else {
            events = await relay.query(Filter(kinds: [9]).tag("h", Array(directory.keys)).limit(120))
        }
        guard connection === relay, !Task.isCancelled else { return [] }
        let feed = WatchInbox.select(events, owner: me, channels: Set(directory.keys),
                                     direct: Set(channels.filter(\.direct).map(\.id)), allActivity: allActivity)
        let authors = Array(Set(feed.map(\.pubkey)))
        guard !authors.isEmpty else { return [] }
        let profiles = await relay.query(Filter(kinds: [0]).authors(authors).limit(authors.count))
        let byAuthor = Dictionary(grouping: profiles, by: \.pubkey)
        return feed.compactMap { event in
            guard let channel = directory[event.tag("h") ?? ""] else { return nil }
            let profile = byAuthor[event.pubkey]?.max { $0.createdAt < $1.createdAt }.map(Self.profile)
            let author = Choice(id: event.pubkey, name: profile?.name ?? "Unknown sender", picture: profile?.picture)
            var text = event.content.trimmingCharacters(in: .whitespacesAndNewlines)
            for media in attachments(event) { text = text.replacingOccurrences(of: media.url, with: "") }
            return Update(id: event.id, channel: channel, author: author, preview: text.isEmpty ? "Attachment" : text,
                          date: Date(timeIntervalSince1970: TimeInterval(event.createdAt)))
        }
    }

    func resolvePeople() async {
        guard let relay = connection else { return }
        let token = opening
        let ids = participants.map(\.id)
        for offset in stride(from: 0, to: ids.count, by: 80) {
            let batch = Array(ids.dropFirst(offset).prefix(80))
            let events = await relay.query(Filter(kinds: [0]).authors(batch).limit(batch.count))
            guard !Task.isCancelled, connection === relay, opening == token else { return }
            let profiles = Dictionary(grouping: events, by: \.pubkey)
            participants = participants.map { person in
                guard let event = profiles[person.id]?.max(by: { $0.createdAt < $1.createdAt }) else { return person }
                let value = Self.profile(event)
                return Choice(id: person.id, name: value.name ?? person.name, picture: value.picture ?? person.picture)
            }
        }
    }

    func directConversation(with person: Choice) async throws -> Choice {
        guard let relay = connection, participants.contains(where: { $0.id == person.id }) else {
            throw URLError(.notConnectedToInternet)
        }
        let token = opening
        let id = try await relay.openDirectMessage(peer: person.id)
        guard connection === relay, opening == token, !Task.isCancelled else { throw CancellationError() }
        if let existing = channels.first(where: { $0.id == id }) {
            guard existing.directPeer == person.id else { throw URLError(.badServerResponse) }
            return existing
        }
        let dm = Choice(id: id, name: person.name, picture: person.picture, direct: true,
                        participantCount: 1, directPeer: person.id)
        channels.append(dm)
        channels.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return dm
    }

    func open(_ picked: Choice) {
        guard let relay = connection else { return }
        let attempt = generation
        Task { await load(relay, picked, attempt) }
    }

    /// Switch to another paired community; it opens on the channel last used there.
    func enter(_ picked: Choice) {
        guard picked.id != community?.id else { return }
        PairingStore.choose(picked.id)
        channel = nil
        channels = []
        agents = []
        agent = nil
        lines = []
        shown = []
        working = [:]
        refreshBusy()
        reconnect()
    }

    /// Switch the conversation to `picked`: its agents, its recent messages, then live ones.
    private func load(_ relay: RelayConnection, _ picked: Choice, _ attempt: Int) async {
        opening += 1
        let token = opening
        if let subscription { await relay.unsubscribe(subscription) }
        subscription = nil
        let members = (await relay.query(Filter(kinds: [39002]).tag("d", [picked.id]).limit(1)))
            .max { $0.createdAt < $1.createdAt }?.tags
            .filter { $0.count > 1 && $0[0] == "p" && $0[1] != me } ?? []
        let bots = Array(Set(members.filter { $0.dropFirst(2).contains("bot") }.map { $0[1] }))
        var profiles: [String: (name: String?, picture: String?)] = [:]
        var seenParticipants = Set<String>()
        var memberIDs = members.map { $0[1] }.filter { seenParticipants.insert($0).inserted }
        if memberIDs.isEmpty, let peer = picked.directPeer { memberIDs = [peer] }
        let headerIDs = Array(memberIDs.prefix(4))
        let profileIDs = Array(Set(bots + headerIDs))
        if !profileIDs.isEmpty {
            let found = await relay.query(Filter(kinds: [0]).authors(profileIDs).limit(profileIDs.count))
            for (pubkey, versions) in Dictionary(grouping: found, by: \.pubkey) {
                if let latest = versions.max(by: { $0.createdAt < $1.createdAt }) { profiles[pubkey] = Self.profile(latest) }
            }
        }
        let found = bots
            .map { Choice(id: $0, name: profiles[$0]?.name ?? String($0.prefix(8)) + "…", picture: profiles[$0]?.picture) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        let chosen = found.first { $0.id == PairingStore.agent(for: picked.id) } ?? found.first
        let from = now()
        let history = (await relay.query(Filter(kinds: [9, 40002, 45001, 45003]).tag("h", [picked.id]).limit(40))).sorted { $0.createdAt < $1.createdAt }
        guard generation == attempt, opening == token, connection === relay else { return }
        if let pairing { PairingStore.setChannel(picked.id, for: pairing.relay) }
        channel = picked
        participants = memberIDs.map { id in
            let peer = id == picked.directPeer
            return Choice(id: id, name: profiles[id]?.name ?? (peer ? picked.name : String(id.prefix(8)) + "…"),
                          picture: profiles[id]?.picture ?? (peer ? picked.picture : nil))
        }
        // A Solo may omit the bot role. Reuse the header identity for display only.
        if picked.channelIcon == .messageCircle, participants.count == 1 {
            agents = participants
            agent = participants.first
        } else {
            agents = found
            agent = chosen
        }
        lines = []
        shown = []
        working = [:]
        refreshBusy()
        history.forEach(show)
        let live = try? await relay.subscribe(channel: picked.id, since: from) { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == attempt, self.opening == token, self.channel?.id == picked.id else { return }
                self.show(event)
            }
        }
        if generation == attempt, opening == token {
            subscription = live
        } else if let live {
            await relay.unsubscribe(live)
        }
    }

    private func show(_ event: NostrEvent) {
        if event.kind == 20002 {
            // Agents repeat this every few seconds while they work.
            if event.pubkey != me {
                // Matches the phone app: an indicator lasts this long without a fresh signal.
                working[event.pubkey] = Date().addingTimeInterval(8)
                refreshBusy()
            }
            return
        }
        // A message from someone ends their indicator: the answer has arrived.
        if working.removeValue(forKey: event.pubkey) != nil { refreshBusy() }
        guard shown.insert(event.id).inserted else { return }
        let media = attachments(event)
        // The attachment is shown as a picture, so its address is dropped from the text.
        var text = event.content
        for item in media {
            let escaped = NSRegularExpression.escapedPattern(for: item.url)
            text = text.replacingOccurrences(of: "!\\[[^\\]]*\\]\\(\(escaped)\\)", with: "", options: .regularExpression)
                .replacingOccurrences(of: item.url, with: "")
        }
        append(id: event.id, mine: event.pubkey == me, text: text, media: media, author: event.pubkey, root: MessageTarget.threadRoot(event.tags))
    }

    private func append(id: String, mine: Bool, text: String, media: [Attachment] = [], author: String? = nil, root: String? = nil) {
        guard let channel else { return }
        let target = MessageTarget(channel: channel.id, id: id, author: author ?? me, root: root)
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        lines.append(Line(target: target, id: id, mine: mine, text: trimmed, styled: markdown(trimmed), media: media))
    }

    /// Recompute who is working, and keep checking until nobody is.
    private func refreshBusy() {
        expiry?.cancel()
        let now = Date()
        working = working.filter { $0.value > now }
        switch working.count {
        case 0: busy = nil
        case 1: busy = (agents.first { $0.id == working.keys.first }?.name ?? "Someone") + " is working"
        default: busy = "\(working.count) are working"
        }
        if !working.isEmpty {
            expiry = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if !Task.isCancelled { self?.refreshBusy() }
            }
        }
    }

    private var reactionKey: String { "watch.reactions.\(pairing?.relay ?? "").\(me)" }

    private var ranking: QuickReactions {
        guard let data = UserDefaults.standard.data(forKey: reactionKey),
              let value = try? JSONDecoder().decode(QuickReactions.self, from: data) else { return QuickReactions() }
        return value
    }

    func frequentEmoji() async -> [String] {
        return ranking.six()
    }

    func perform(_ target: MessageTarget, reaction: String? = nil, reply: String? = nil) async throws {
        guard let relay = connection, status == .connected, channel?.id == target.channel,
              lines.contains(where: { $0.target == target }) else { throw URLError(.notConnectedToInternet) }
        let key = reactionKey
        if let reaction {
            try await relay.react(reaction, to: target)
            guard key == reactionKey else { return }
            var updated = ranking
            updated.record(reaction)
            UserDefaults.standard.set(try? JSONEncoder().encode(updated), forKey: key)
        } else if let text = reply?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty {
            let id = try await relay.reply(text, to: target)
            if key == reactionKey, channel?.id == target.channel, shown.insert(id).inserted {
                append(id: id, mine: true, text: text, root: target.root)
            }
        }
    }

    func choose(_ picked: Choice) {
        agent = picked
        if let channel { PairingStore.setAgent(picked.id, for: channel.id) }
    }

    @Published var drafts: [String: String] = [:]
    @Published var sending = Set<String>()
    @Published var deliveryError: String?

    func submit(_ input: String, to target: String) {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !text.isEmpty, !sending.contains(target) else { return }
        drafts[target] = text
        guard let relay = connection, channel?.id == target, status == .connected else {
            deliveryError = "Not sent. Reopen the conversation to review your draft."
            return
        }
        let author = me
        let communityID = pairing?.relay
        sending.insert(target)
        Task {
            defer { sending.remove(target) }
            do {
                let id = try await relay.sendMessage(channel: target, text: text)
                guard me == author, pairing?.relay == communityID else { return }
                if drafts[target] == text { drafts[target] = nil }
                if channel?.id == target, shown.insert(id).inserted { append(id: id, mine: true, text: text) }
            } catch {
                guard me == author, pairing?.relay == communityID else { return }
                deliveryError = "Delivery unconfirmed. Check the conversation before retrying. Your draft is saved."
            }
        }
    }

    /// A profile's display name and picture address, where it has them.
    private static func profile(_ event: NostrEvent) -> (name: String?, picture: String?) {
        guard let json = try? JSONSerialization.jsonObject(with: Data(event.content.utf8)) as? [String: Any] else { return (nil, nil) }
        func text(_ key: String) -> String? {
            (json[key] as? String).flatMap { $0.trimmingCharacters(in: .whitespaces).isEmpty ? nil : $0 }
        }
        return (text("display_name") ?? text("name"), text("picture"))
    }
}
