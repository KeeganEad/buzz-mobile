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
    var forum = false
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
    @Published private(set) var account = UUID()
    @Published private(set) var unavailable = false
    @Published private(set) var actionSession = UUID()
    private var requested: String?
    private var directoryRevision = 0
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
            retry?.cancel()
            generation += 1
            account = UUID()
            status = .notPaired
            let old = connection
            connection = nil
            pairing = nil
            me = ""
            follow(nil)
            channels = []
            community = nil
            communities = []
            media = nil
            Task { await old?.close() }
            return
        }
        retry?.cancel()
        generation += 1
        let attempt = generation
        let old = connection
        connection = nil
        subscription = nil
        if me != key.pubkey || pairing?.relay != paired.relay {
            account = UUID()
            actionSession = UUID()
            requested = nil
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
                let found = try await myChannels(relay)
                guard generation == attempt, connection === relay else { return }
                failures = 0
                channels = found
                status = .connected
                follow(requested)
            } catch {
                await relay.close()
                guard generation == attempt else { return }
                connection = nil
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
    private func myChannels(_ relay: RelayConnection) async throws -> [Choice] {
        let hidden = WatchInbox.hidden(try await relay.completeQuery(Filter(kinds: [30622]).tag("p", [me]).limit(1)))
        let filter = Filter(kinds: [39002]).tag("p", [me]).limit(500)
        let memberships = try await WatchInbox.memberships { cursor in
            try await relay.completeQuery(cursor.map { filter.before($0) } ?? filter, timeout: 30)
        }
        let members = Dictionary(grouping: memberships) { $0.tag("d") ?? "" }
        let ids = members.keys.filter { !$0.isEmpty }
        if ids.isEmpty { return [] }
        var metadata: [NostrEvent] = []
        var starts: [NostrEvent] = []
        let since = now() - 7200
        for batch in WatchInbox.batches(ids) {
            try Task.checkCancellation()
            metadata += try await relay.completeQuery(Filter(kinds: [39000]).tag("d", batch).limit(batch.count), timeout: 20)
            starts += await relay.query(Filter(kinds: [48100]).tag("h", batch).since(since).limit(500))
        }
        let backing = WatchInbox.backingIDs(starts, members: members)
        let latestMetadata = Dictionary(grouping: metadata) { $0.tag("d") ?? "" }
            .values.compactMap { $0.max { $0.createdAt < $1.createdAt } }
            .filter { WatchInbox.visible($0, hidden: hidden, backing: backing) }
        let dms = latestMetadata.filter(WatchInbox.isDirect)
        var peers: [String: [String]] = [:]
        for dm in dms {
            guard let id = dm.tag("d") else { continue }
            let tags = members[id]?.max(by: { $0.createdAt < $1.createdAt })?.tags ?? dm.tags
            peers[id] = tags.filter { $0.count > 1 && $0[0] == "p" && $0[1] != me }.map { $0[1] }
        }
        let keys = Array(Set(peers.values.flatMap { $0 }))
        var labels: [String: String] = [:]
        var pictures: [String: String] = [:]
        for batch in WatchInbox.batches(keys) {
            for profile in await relay.query(Filter(kinds: [0]).authors(batch).limit(batch.count)) {
                let identity = Self.profile(profile)
                labels[profile.pubkey] = identity.name
                pictures[profile.pubkey] = identity.picture
            }
        }
        return latestMetadata.compactMap { latest -> Choice? in
                guard let id = latest.tag("d"), !id.isEmpty else { return nil }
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
                              directPeer: WatchInbox.isDirect(latest) && participants.count == 1 ? participants[0] : nil,
                              channelIcon: peers[id] == nil ? icon : nil, forum: latest.tag("t") == "forum")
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

    private func refreshDirectory(_ relay: RelayConnection) async throws -> [Choice] {
        directoryRevision += 1
        let revision = directoryRevision
        let found = try await myChannels(relay)
        guard connection === relay, !Task.isCancelled else { throw CancellationError() }
        if revision == directoryRevision { channels = found }
        return found
    }

    private func page(_ relay: RelayConnection, _ filter: Filter, limit: Int) async throws -> [NostrEvent] {
        try await WatchInbox.visiblePage(limit: limit) { cursor in
            let query = cursor.map { filter.before($0) } ?? filter
            return try await relay.completeQuery(query.limit(limit))
        }
    }

    func inbox(allActivity: Bool) async throws -> [Update] {
        guard let relay = connection else { throw URLError(.notConnectedToInternet) }
        let channels = try await refreshDirectory(relay)
        guard !channels.isEmpty else { return [] }
        let directory = Dictionary(uniqueKeysWithValues: channels.map { ($0.id, $0) })
        let filter = Filter(kinds: WatchInbox.kinds)
        var events: [NostrEvent] = []
        if allActivity {
            events = try await page(relay, filter.tag("p", [me]), limit: 60)
        }
        let ids = channels.filter { !allActivity || $0.direct }.map(\.id)
        for batch in WatchInbox.batches(ids) {
            if allActivity {
                events += try await page(relay, filter.tag("h", batch), limit: 60)
            } else {
                events += try await WatchInbox.updates(channels: batch, owner: me) { remaining, cursor in
                    let query = filter.tag("h", remaining).limit(120)
                    return try await relay.completeQuery(cursor.map { query.before($0) } ?? query)
                }
            }
        }
        guard connection === relay, !Task.isCancelled else { throw CancellationError() }
        let feed = WatchInbox.select(events, owner: me, channels: Set(directory.keys),
                                     direct: Set(channels.filter(\.direct).map(\.id)), allActivity: allActivity)
        let authors = Array(Set(feed.map(\.pubkey)))
        guard !authors.isEmpty else { return [] }
        let profiles = await relay.query(Filter(kinds: [0]).authors(authors).limit(authors.count))
        guard connection === relay, !Task.isCancelled else { throw CancellationError() }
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
        let roster = try await relay.writerRoster(id)
        guard connection === relay, opening == token, !Task.isCancelled else { throw CancellationError() }
        let tags = roster.tags
        guard let peers = DraftAddress.directPeers(tags: tags, owner: me, requested: person.id),
              channels.first(where: { $0.id == id })?.direct != false else { throw URLError(.badServerResponse) }
        let count = peers.count
        let dm = Choice(id: id, name: count == 1 ? person.name : "Group message",
                        picture: count == 1 ? person.picture : nil, direct: true,
                        participantCount: count, directPeer: count == 1 ? person.id : nil)
        directoryRevision += 1
        channels.removeAll { $0.id == id }
        channels.append(dm)
        channels.sort { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        return dm
    }

    @Published private(set) var senderNames: [String: String] = [:]
    private(set) var focusID: String?

    func didFocus(_ id: String) {
        if focusID == id { focusID = nil }
    }

    func navigate(_ id: String?, event: String?) {
        focusID = event
        follow(id)
    }

    func follow(_ id: String?) {
        actionSession = UUID()
        opening += 1
        senderNames = [:]
        requested = id
        unavailable = false
        if let relay = connection, let old = subscription {
            Task { await relay.unsubscribe(old) }
        }
        subscription = nil
        channel = nil
        participants = []
        lines = []
        agents = []
        agent = nil
        working.removeAll()
        refreshBusy()
        guard let id, status == .connected, let relay = connection else { return }
        guard let picked = channels.first(where: { $0.id == id }) else {
            unavailable = true
            return
        }
        let attempt = generation
        let token = opening
        Task { await load(relay, picked, attempt, token) }
    }

    func retryConversation() {
        guard let id = requested, let relay = connection else { return }
        let token = opening
        unavailable = false
        Task {
            let refreshed = try? await refreshDirectory(relay)
            guard connection === relay, opening == token else { return }
            guard refreshed != nil else { unavailable = true; return }
            follow(id)
        }
    }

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
    private func load(_ relay: RelayConnection, _ picked: Choice, _ attempt: Int, _ token: Int) async {
        let roster: [NostrEvent]
        if picked.direct {
            roster = (try? await relay.writerRoster(picked.id)).map { [$0] } ?? []
        } else {
            roster = await relay.query(Filter(kinds: [39002]).tag("d", [picked.id]).limit(1))
        }
        guard opening == token, generation == attempt, connection === relay else { return }
        let tags = roster.max { $0.createdAt < $1.createdAt }?.tags ?? []
        let members = tags.filter { $0.count > 1 && $0[0] == "p" && $0[1] != me }
        if picked.direct && DraftAddress.directPeers(tags: tags, owner: me) == nil {
            unavailable = true
            return
        }
        let bots = Array(Set(members.filter { $0.dropFirst(2).contains("bot") }.map { $0[1] }))
        var profiles: [String: (name: String?, picture: String?)] = [:]
        var seenParticipants = Set<String>()
        let memberIDs = members.map { $0[1] }.filter { seenParticipants.insert($0).inserted }
        let headerIDs = Array(memberIDs.prefix(4))
        let from = now()
        let history = try? await relay.completeQuery(Filter(kinds: WatchInbox.kinds).tag("h", [picked.id]).limit(40))
        guard generation == attempt, opening == token, connection === relay else { return }
        guard var history else { unavailable = true; return }
        if let focusID, !history.contains(where: { $0.id == focusID }) {
            let query = Filter(kinds: WatchInbox.kinds).ids([focusID]).tag("h", [picked.id]).limit(1)
            let matches = try? await relay.completeQuery(query)
            guard generation == attempt, opening == token, connection === relay else { return }
            if let selected = matches?.first(where: { WatchInbox.matches($0, id: focusID, channel: picked.id) }) {
                history.append(selected)
            }
        }
        let profileIDs = Array(Set(bots + headerIDs + history.map(\.pubkey)))
        for batch in WatchInbox.batches(profileIDs) {
            let found = await relay.query(Filter(kinds: [0]).authors(batch).limit(batch.count))
            guard opening == token, generation == attempt, connection === relay else { return }
            for (pubkey, versions) in Dictionary(grouping: found, by: \.pubkey) {
                if let latest = versions.max(by: { $0.createdAt < $1.createdAt }) { profiles[pubkey] = Self.profile(latest) }
            }
        }
        let found = bots
            .map { Choice(id: $0, name: profiles[$0]?.name ?? String($0.prefix(8)) + "…", picture: profiles[$0]?.picture) }
            .sorted { $0.name.lowercased() < $1.name.lowercased() }
        let chosen = found.first { $0.id == PairingStore.agent(for: picked.id) } ?? found.first
        senderNames = profiles.compactMapValues { $0.name }
        participants = memberIDs.map { id in
            let peer = id == picked.directPeer
            return Choice(id: id, name: profiles[id]?.name ?? (peer ? picked.name : String(id.prefix(8)) + "…"),
                          picture: profiles[id]?.picture ?? (peer ? picked.picture : nil))
        }
        if picked.direct {
            let peer = participants.count == 1 ? participants.first : nil
            let names = participants.prefix(3).map(\.name).joined(separator: ", ")
            let title = participants.count > 3 ? names + " +\(participants.count - 3)" : names
            let current = Choice(id: picked.id, name: title, picture: peer?.picture, direct: true,
                                 participantCount: participants.count, directPeer: peer?.id)
            channel = current
            if let index = channels.firstIndex(where: { $0.id == picked.id }) { channels[index] = current }
        } else {
            channel = picked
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
        history.sorted { $0.createdAt < $1.createdAt }.forEach(show)
        let live = try? await relay.subscribe(channel: picked.id, since: from) { [weak self] event in
            Task { @MainActor in
                guard let self, self.generation == attempt, self.opening == token, self.channel?.id == picked.id else { return }
                self.show(event)
                if event.kind != 20002, event.pubkey != self.me, self.senderNames[event.pubkey] == nil {
                    let profiles = await relay.query(Filter(kinds: [0]).authors([event.pubkey]).limit(1))
                    guard self.opening == token, self.connection === relay,
                          let profile = profiles.first(where: { $0.pubkey == event.pubkey }) else { return }
                    self.senderNames[event.pubkey] = Self.profile(profile).name
                }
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
        if event.pubkey == me, let channel,
           let address = drafts.first(where: {
               $0.key == self.address(channel.id, parent: $0.key.parent) &&
                   $0.value.pending?.id == event.id
           })?.key {
            drafts[address] = nil
            errors[address] = nil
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

    enum DeliveryFailure: LocalizedError {
        case offline, changed, retryBlocked, uncertain, reactionUnknown, notSent, expired
        var errorDescription: String? {
            switch self {
            case .expired: "The original message is unconfirmed. Sending a new copy could duplicate it."
            case .notSent: "Not sent. Check your connection and permissions."
            case .offline: "Not sent. Reconnect and try again."
            case .changed: "Not sent. Check the conversation and recipients before trying again."
            case .retryBlocked: "Retry blocked. The original delivery is unconfirmed. Check recipients and history before retrying."
            case .uncertain: "Delivery unconfirmed. Check the conversation before retrying. Your draft is saved."
            case .reactionUnknown: "Reaction unconfirmed. Check Buzz on your phone before retrying."
            }
        }
    }

    @Published private(set) var drafts: [DraftAddress: WatchDraft] = {
        guard let data = UserDefaults.standard.data(forKey: "watch.pending.v1") else { return [:] }
        return (try? JSONDecoder().decode([DraftAddress: WatchDraft].self, from: data)) ?? [:]
    }() {
        didSet {
            if let data = try? JSONEncoder().encode(drafts) {
                UserDefaults.standard.set(data, forKey: "watch.pending.v1")
            }
        }
    }
    @Published var sending = Set<DraftAddress>()
    @Published var errors: [DraftAddress: String] = [:]
    @Published private(set) var expiredIDs: [DraftAddress: String] = [:]

    var savedReplies: [DraftAddress] {
        guard let channel else { return [] }
        return drafts.keys.filter { key in
            guard let parent = key.parent else { return false }
            return key == address(channel.id, parent: parent) && !sending.contains(key)
        }.sorted { ($0.parent ?? "") < ($1.parent ?? "") }
    }

    func restoreParent(_ destination: DraftAddress) async throws -> MessageTarget {
        let token = opening
        guard let parent = destination.parent, let channel,
              destination == address(channel.id, parent: parent) else { throw DeliveryFailure.changed }
        if let loaded = lines.first(where: { $0.id == parent }) { return loaded.target }
        guard let relay = connection else { throw DeliveryFailure.offline }
        let events = try await relay.completeQuery(Filter(kinds: WatchInbox.kinds).ids([parent]).tag("h", [channel.id]).limit(1))
        guard token == opening, connection === relay, drafts[destination] != nil,
              let event = events.first(where: { $0.id == parent && $0.tag("h") == channel.id }) else {
            throw URLError(.resourceUnavailable)
        }
        let alreadyLoaded = shown.contains(parent)
        show(event)
        guard let line = lines.first(where: { $0.id == parent }) else { throw URLError(.resourceUnavailable) }
        if !alreadyLoaded, lines.last?.id == parent {
            lines.removeLast()
            lines.insert(line, at: 0)
        }
        return line.target
    }

    func address(_ channel: String, parent: String? = nil) -> DraftAddress {
        DraftAddress(relay: pairing?.relay ?? "", owner: me, channel: channel, parent: parent)
    }

    func edit(_ address: DraftAddress, text: String) {
        guard !sending.contains(address) else { return }
        drafts[address, default: WatchDraft(text)].text = text
    }

    func discard(_ address: DraftAddress) {
        guard !sending.contains(address) else { return }
        drafts[address] = nil
        errors[address] = nil
        expiredIDs[address] = nil
    }

    private func checkRecipients(_ relay: RelayConnection, channel id: String, peers: [String], token: Int) async -> Bool {
        let roster = try? await relay.writerRoster(id)
        guard token == opening, connection === relay, status == .connected, channel?.id == id,
              !Task.isCancelled else { return false }
        guard let roster, DraftAddress.directPeers(tags: roster.tags, owner: me) == Set(peers) else {
            errors[address(id)] = "Couldn’t confirm the same recipients. Review the chat before trying again."
            follow(id)
            return false
        }
        return true
    }

    func react(_ glyph: String, to target: MessageTarget, account session: UUID) async throws {
        guard session == actionSession, channel?.id == target.channel, channel?.forum == false,
              lines.contains(where: { $0.target == target }) else { throw DeliveryFailure.changed }
        guard let relay = connection, status == .connected else { throw DeliveryFailure.offline }
        if channel?.direct == true {
            guard await checkRecipients(relay, channel: target.channel, peers: participants.map(\.id), token: opening),
                  session == actionSession, connection === relay, channel?.id == target.channel else {
                throw DeliveryFailure.changed
            }
        }
        let key = reactionKey
        do { try await relay.react(glyph, to: target) }
        catch is RelayRefused { throw DeliveryFailure.notSent }
        catch { throw DeliveryFailure.reactionUnknown }
        guard key == reactionKey else { return }
        var updated = ranking
        updated.record(glyph)
        UserDefaults.standard.set(try? JSONEncoder().encode(updated), forKey: key)
    }

    func choose(_ picked: Choice) {
        agent = picked
        if let channel { PairingStore.setAgent(picked.id, for: channel.id) }
    }

    func capture(_ input: String, at destination: DraftAddress, session: UUID) -> WatchSubmission {
        WatchSubmission.capture(input, at: destination, session: session, in: &drafts)
    }

    func block(_ submission: WatchSubmission, at destination: DraftAddress) {
        guard drafts[destination] != nil else { return }
        let reason: DeliveryFailure = submission.pendingID == nil ? .changed : .retryBlocked
        errors[destination] = reason.localizedDescription
    }

    func submit(_ input: String, to destination: DraftAddress, session: UUID, replacing: String? = nil) {
        guard !sending.contains(destination) else { return }
        let submission = capture(input, at: destination, session: session)
        Task {
            do { try await deliver(submission, to: destination, replacing: replacing) }
            catch { errors[destination] = error.localizedDescription }
        }
    }

    func deliver(_ submission: WatchSubmission, to destination: DraftAddress, reply: MessageTarget? = nil,
                 replacing: String? = nil) async throws {
        guard submission.belongs(to: actionSession) else {
            block(submission, at: destination)
            return
        }
        guard submission.canStart(stored: drafts[destination], shown: shown) else {
            if let id = submission.pendingID, shown.contains(id), drafts[destination]?.pending?.id == id,
               destination == address(destination.channel, parent: reply?.id) { discard(destination) }
            return
        }
        let blocked: DeliveryFailure = submission.pendingID == nil ? .changed : .retryBlocked
        let text = submission.text
        guard !text.isEmpty, !sending.contains(destination) else { throw blocked }
        if let replacing {
            guard drafts[destination]?.pending?.id == replacing, expiredIDs[destination] == replacing,
                  drafts[destination]?.text == text else { throw blocked }
        }
        expiredIDs[destination] = nil
        edit(destination, text: text)
        guard destination == address(destination.channel, parent: reply?.id),
              let channel, channel.id == destination.channel, !channel.forum,
              let pairing, let key = try? WatchKey(hex: pairing.secret), key.pubkey == me else {
            throw blocked
        }
        if let reply, !lines.contains(where: { $0.target == reply }) { throw blocked }
        guard let relay = connection, status == .connected else {
            throw drafts[destination]?.pending == nil ? DeliveryFailure.offline : DeliveryFailure.uncertain
        }
        let peers = channel.direct ? participants.map(\.id) : []
        sending.insert(destination)
        defer { sending.remove(destination) }
        let token = opening
        var draft = drafts[destination] ?? WatchDraft(text)
        let prior = draft.pending
        if let prior, WatchDraft.expired(prior) || replacing != nil {
            let matches = try? await relay.completeQuery(Filter(kinds: [9]).ids([prior.id]).limit(1))
            if matches?.contains(where: { $0.id == prior.id }) == true ||
                WatchDraft.confirmed(prior, shown: shown, stored: drafts[destination]) {
                drafts[destination] = nil
                errors[destination] = nil
                return
            }
            guard token == opening, connection === relay else { throw DeliveryFailure.uncertain }
            guard matches != nil else { throw DeliveryFailure.uncertain }
            guard prior.tags == destination.tags(peers: peers, reply: reply) else { throw blocked }
            guard replacing == prior.id else {
                expiredIDs[destination] = prior.id
                throw DeliveryFailure.expired
            }
            draft = WatchDraft(text)
        }
        if channel.direct {
            let approved = await checkRecipients(relay, channel: channel.id, peers: peers, token: token)
            if WatchDraft.confirmed(prior, shown: shown, stored: drafts[destination]) {
                drafts[destination] = nil
                errors[destination] = nil
                return
            }
            guard approved, token == opening, connection === relay, self.channel?.id == destination.channel,
                  destination == address(channel.id, parent: reply?.id) else { throw blocked }
        }
        let tags = destination.tags(peers: peers, reply: reply)
        let event: NostrEvent
        do { event = try draft.prepare(key: key, tags: tags) }
        catch { throw blocked }
        drafts[destination] = draft
        errors[destination] = nil
        do { try await relay.publish(event) }
        catch let error as RelayRefused {
            guard drafts[destination]?.pending?.id == event.id else { return }
            if prior?.id != event.id {
                drafts[destination]?.refused(event.id, previous: prior)
                throw DeliveryFailure.notSent
            }
            if error.reason.contains("timestamp too far") {
                let matches = try? await relay.completeQuery(Filter(kinds: [9]).ids([event.id]).limit(1))
                if matches?.contains(where: { $0.id == event.id }) == true || drafts[destination] == nil {
                    drafts[destination] = nil
                    return
                }
                if matches != nil {
                    expiredIDs[destination] = event.id
                    throw DeliveryFailure.expired
                }
                throw DeliveryFailure.uncertain
            }
            throw DeliveryFailure.uncertain
        }
        catch {
            if drafts[destination]?.event?.id == event.id { throw DeliveryFailure.uncertain }
            return // A signed echo already confirmed this event.
        }
        if drafts[destination]?.event?.id == event.id { drafts[destination] = nil }
        guard destination == address(destination.channel, parent: reply?.id),
              self.channel?.id == destination.channel, shown.insert(event.id).inserted else { return }
        append(id: event.id, mine: true, text: text, root: reply?.root)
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
