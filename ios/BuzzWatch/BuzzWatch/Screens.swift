import BuzzWatchCore
import SwiftUI

enum Route: Hashable {
    case inbox, messages, newMessage, search, conversation(String, event: String? = nil)
    case channels, communities, agents
    case emoji(DraftAddress, UUID)
    case people, contact(Choice)
    case actions(MessageTarget, UUID, UUID)
    case picture(String)
    case create(Creation)
}

enum Creation: String, CaseIterable {
    case chat = "New Chat"
    case dm = "New DM"
    case channel = "New Channel"

    var icon: BuzzIcon {
        switch self {
        case .chat: .messageCircle
        case .dm: .messageSquare
        case .channel: .hash
        }
    }
}

private struct CreationPreview: View {
    let action: Creation
    @State private var text = ""

    private var prompt: String {
        switch action {
        case .chat: "First message"
        case .dm: "Recipient"
        case .channel: "Channel name"
        }
    }

    var body: some View {
        Form {
            Section {
                TextField(prompt, text: $text)
            } footer: {
                Text("Read-only preview. Nothing will be sent or created.")
            }
        }
        .navigationTitle(action.rawValue)
    }
}

struct RootView: View {
    @EnvironmentObject private var model: WatchModel
    @State private var path: [Route] = []

    var body: some View {
        NavigationStack(path: $path) {
            List {
                Section {
                    homeRow("Inbox", .inbox, .inbox)
                    homeRow("Messages", .messageCircle, .messages)
                    homeRow("Search", .search, .search)
                    if model.communities.count > 1 {
                        homeRow(model.community?.name ?? "Community", .hash, .communities)
                    }
                }
            }
            .navigationTitle("Buzz")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .inbox, .messages, .search:
                    Directory(route: route, switchChannel: { path.append(.channels) }, newMessage: { path.append(.newMessage) }) { choice, event in
                        path.append(.conversation(choice.id, event: event))
                    }
                case .newMessage:
                    List {
                        ForEach(Creation.allCases, id: \.self) { action in
                            homeRow(action.rawValue, action.icon, .create(action))
                        }
                    }
                    .navigationTitle("New")
                case .create(let action):
                    CreationPreview(action: action)
                case .conversation(let id, _):
                    if model.channel?.id == id {
                        Conversation(path: $path)
                    } else if model.unavailable {
                        Button("Retry opening chat") { model.retryConversation() }
                    } else if model.status == .connected || model.status == .connecting {
                        ProgressView("Opening…")
                    } else {
                        Text("Waiting for connection…")
                    }
                case .channels:
                    Picker(
                        title: "Channel", choices: model.channels, selected: model.channel?.id,
                        switcher: model.communities.count > 1 ? model.community?.name : nil,
                        onSwitch: { path.append(.communities) }
                    ) {
                        path = Array(path.dropLast()) + [.conversation($0.id)]
                    }
                case .communities:
                    Picker(title: "Community", choices: model.communities, selected: model.community?.id) {
                        model.enter($0)
                        path = []
                    }
                case .people: PeopleList(path: $path)
                case .contact(let person): ContactCard(person: person, path: $path)
                case .emoji(let target, let session):
                    ReactionPicker { glyph in
                        guard path.last == .emoji(target, session), model.channel?.id == target.channel else { return }
                        path.removeLast()
                        model.submit(glyph, to: target, session: session)
                    }
                case .agents:
                    if model.agents.isEmpty {
                        Text("No agents in this conversation.")
                            .multilineTextAlignment(.center)
                            .navigationTitle("Agents")
                    } else {
                        Picker(title: "Agents", choices: model.agents, selected: model.agent?.id, pictures: true) {
                            model.choose($0)
                            path.removeLast()
                        }
                    }
                case .actions(let target, let account, let presentation):
                    if account == model.actionSession {
                        MessageActions(target: target, account: account, presentation: presentation, address: model.address(target.channel, parent: target.id), path: $path)
                    }
                case .picture(let url): FullPicture(url: url)
                }
            }
        }
        .onChange(of: model.account) { _, _ in path = [] }
        .onChange(of: model.actionSession) { _, session in
            if let index = path.firstIndex(where: {
                if case .actions(_, let previous, _) = $0 { return previous != session }
                return false
            }) { path.removeSubrange(index...) }
        }
        .onChange(of: path.last(where: { if case .conversation = $0 { return true }; return false })) { _, route in
            if case .conversation(let id, let event) = route { model.navigate(id, event: event) }
            else { model.navigate(nil, event: nil) }
        }
    }

    private func homeRow(_ title: String, _ icon: BuzzIcon, _ route: Route) -> some View {
        Button { path.append(route) } label: {
            HStack(spacing: 9) {
                icon.glyph(size: 22).foregroundStyle(Theme.primary).frame(width: 24).accessibilityHidden(true)
                Text(title).font(.headline)
            }
            .frame(maxWidth: .infinity, minHeight: 36, alignment: .leading)
            .contentShape(Rectangle())
        }
        .listRowBackground(RoundedRectangle(cornerRadius: 18).fill(Theme.surface))
    }
}

private struct InboxFeed: View {
    let allActivity: Bool
    let open: (Choice, String?) -> Void
    @EnvironmentObject private var model: WatchModel
    @State private var refresh = 0
    @State private var failed = false
    @State private var items: [WatchModel.Update]?
    @State private var groups: [ActivityGroup] = []

    private struct ActivityGroup {
        let title: String
        var items: [WatchModel.Update]
    }

    private func sections(_ feed: [WatchModel.Update]) -> [ActivityGroup] {
        var unreadIDs = Set<String>()
        #if DEBUG && targetEnvironment(simulator)
        let file = URL.documentsDirectory.appending(path: "PreviewUnreadEvents.json")
        if let data = try? Data(contentsOf: file), let ids = try? JSONDecoder().decode(Set<String>.self, from: data) {
            unreadIDs = ids
        }
        #endif
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var unread: [WatchModel.Update] = []
        var dated: [ActivityGroup] = []
        for item in feed {
            if unreadIDs.contains(item.id) {
                unread.append(item)
                continue
            }
            let day = calendar.startOfDay(for: item.date)
            let age = calendar.dateComponents([.day], from: day, to: today).day ?? 0
            let title: String
            switch age {
            case ...0: title = "Today"
            case 1: title = "Yesterday"
            case 2...6: title = day.formatted(.dateTime.weekday(.wide))
            case 7...13: title = "Last week"
            default:
                title = calendar.isDate(day, equalTo: today, toGranularity: .year)
                    ? day.formatted(.dateTime.month(.wide))
                    : day.formatted(.dateTime.month(.wide).year())
            }
            if dated.last?.title != title { dated.append(ActivityGroup(title: title, items: [])) }
            dated[dated.count - 1].items.append(item)
        }
        if !unread.isEmpty { dated.insert(ActivityGroup(title: "Unread", items: unread), at: 0) }
        return dated
    }

    private func rows(_ items: [WatchModel.Update]) -> some View {
        ForEach(items) { item in
            Button { open(item.channel, item.id) } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 7) {
                        Avatar(choice: item.author, size: 32)
                        VStack(alignment: .leading, spacing: 0) {
                            Text(item.author.name).font(.headline).lineLimit(1)
                            Text(item.channel.direct && item.channel.name == item.author.name ? "Direct message" : item.channel.name).font(.caption2).foregroundStyle(Theme.muted).lineLimit(1)
                        }
                    }
                    Text(markdown(item.preview)).font(.footnote).lineLimit(3)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
            }
            .listRowBackground(RoundedRectangle(cornerRadius: 18).fill(Theme.surface))
        }
    }

    var body: some View {
        List {
            if failed {
                Button("Retry Inbox") { refresh += 1 }
            } else if let items {
                if items.isEmpty {
                    Text(allActivity ? "No recent activity" : "No recent updates").foregroundStyle(Theme.muted)
                }
                if allActivity {
                    ForEach(groups, id: \.title) { group in
                        Section(group.title) { rows(group.items) }
                    }
                } else {
                    rows(items)
                }
                Button("Refresh") { refresh += 1 }
            } else { ProgressView() }
        }
        .task(id: refresh) {
            failed = false
            items = nil
            do {
                let result = try await model.inbox(allActivity: allActivity)
                guard !Task.isCancelled else { return }
                if allActivity { groups = sections(result) }
                items = result
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
    }
}

private struct ConversationIcon: View {
    let choice: Choice

    var body: some View {
        Group {
            if choice.direct {
                if choice.participantCount > 1 {
                    Text(String(choice.participantCount))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(width: 26, height: 26)
                        .background(Color(white: 0.4), in: Circle())
                        .accessibilityLabel("Group with \(choice.participantCount) others")
                } else {
                    Avatar(choice: choice, size: 26)
                }
            } else if let icon = choice.channelIcon {
                icon.glyph(size: 21)
                    .accessibilityLabel(icon == .lock ? "Private channel" : icon == .messageCircle ? "Chat" : "Channel")
            }
        }
        .frame(width: 26, height: 26)
    }
}

private struct Directory: View {
    let route: Route
    let switchChannel: () -> Void
    let newMessage: () -> Void
    let open: (Choice, String?) -> Void
    @EnvironmentObject private var model: WatchModel
    @State private var query = ""
    @State private var allActivity = false

    var body: some View {
        Group {
            if model.status == .notPaired {
                Text("Pair your watch in Buzz settings on iPhone.")
            } else if model.status != .connected {
                if model.status == .connecting { Connecting() }
                else { Text("Disconnected. Retrying…") }
            } else if route == .inbox {
                TabView(selection: $allActivity) {
                    InboxFeed(allActivity: false, open: open).tag(false)
                    InboxFeed(allActivity: true, open: open).tag(true)
                }
                .tabViewStyle(.page)
            } else if route == .search {
                results.searchable(text: $query, prompt: "Name")
            } else {
                results
            }
        }
        .navigationTitle(route == .inbox ? (allActivity ? "All Activity" : "Updates") : route == .messages ? "Messages" : "Search")
        .toolbar {
            if route == .messages || route == .inbox {
                ToolbarItem(placement: .topBarTrailing) {
                    Button(action: newMessage) { BuzzIcon.plus.glyph(size: 22).foregroundStyle(.white) }
                        .tint(nil)
                        .accessibilityLabel("Create")
                }
            }
        }
    }

    // Only channel IDs from the phone’s read-only Updates snapshot.
    private var unread: [Choice] {
        #if DEBUG && targetEnvironment(simulator)
        let file = URL.documentsDirectory.appending(path: "PreviewUnread.json")
        guard let data = try? Data(contentsOf: file),
              let ids = try? JSONDecoder().decode([String].self, from: data) else { return [] }
        let directory = Dictionary(uniqueKeysWithValues: model.channels.map { ($0.id, $0) })
        return ids.compactMap { directory[$0] }
        #else
        return []
        #endif
    }

    private struct Workspace: Decodable, Identifiable {
        let id: String
        let title: String
        let ids: Set<String>
    }

    @State private var expanded: Set<String> = ["unread"]
    @State private var workspaces: [Workspace] = []

    private var results: some View {
        let matches = model.channels.filter { query.isEmpty || $0.name.localizedCaseInsensitiveContains(query) }
        return Group {
            if route == .messages {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        if matches.isEmpty { Text("No conversations") }
                        section("unread", "Unread", unread)
                        ForEach(workspaces) { workspace in
                            section(workspace.id, workspace.title, matches.filter { workspace.ids.contains($0.id) })
                        }
                        section("solo", "Solo Chats", matches.filter { $0.channelIcon == .messageCircle })
                        section("channels", "All Channels", matches.filter { !$0.direct && $0.channelIcon != .messageCircle })
                        section("dms", "Direct Messages", matches.filter { $0.direct })
                        Button("Switch channel") { switchChannel() }
                    }
                    .padding(.horizontal, 2)
                }
            } else {
                List {
                    if matches.isEmpty { Text(query.isEmpty ? "No conversations" : "No matches") }
                    section("channels", "Channels", matches.filter { !$0.direct })
                    section("dms", "Direct Messages", matches.filter { $0.direct })
                }
            }
        }
        .onAppear {
            #if DEBUG && targetEnvironment(simulator)
            let file = URL.documentsDirectory.appending(path: "PreviewWorkspaces.json")
            if route == .messages, let data = try? Data(contentsOf: file) {
                workspaces = (try? JSONDecoder().decode([Workspace].self, from: data)) ?? []
            }
            #endif
        }
    }

    @ViewBuilder private func section(_ id: String, _ title: String, _ choices: [Choice]) -> some View {
        if !choices.isEmpty {
            if route == .messages {
                let isOpen = expanded.contains(id)
                Group {
                    Button {
                        withAnimation {
                            if isOpen { expanded.remove(id) } else { expanded.insert(id) }
                        }
                    } label: {
                        HStack {
                            Text(title).font(.footnote.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.85)
                            Spacer(minLength: 3)
                            BuzzIcon.chevronDown.glyph(size: 17)
                                .rotationEffect(.degrees(isOpen ? 0 : -90))
                                .foregroundStyle(Theme.muted)
                                .accessibilityHidden(true)
                        }
                        .padding(.horizontal, 13)
                        .padding(.vertical, 3)
                        .frame(maxWidth: .infinity, minHeight: 36)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .overlay(alignment: .bottom) {
                        if !isOpen {
                            Rectangle().fill(Color(white: 0.22)).frame(height: 1)
                                .padding(.horizontal, 13).allowsHitTesting(false)
                        }
                    }
                    .accessibilityValue(isOpen ? "Expanded" : "Collapsed")
                    if isOpen {
                        ForEach(choices) { choice in
                            Button { open(choice, nil) } label: {
                                conversationLabel(choice)
                                    .padding(.horizontal, 13)
                                    .padding(.vertical, 6)
                                    .frame(maxWidth: .infinity, minHeight: 56, alignment: .leading)
                                    .background(Color(white: 0.135), in: RoundedRectangle(cornerRadius: 16))
                            }
                            .buttonStyle(.plain)
                            .padding(.bottom, 5)
                        }
                    }
                }
            } else {
                Section(title) { conversationRows(choices) }
            }
        }
    }

    private func conversationRows(_ choices: [Choice]) -> some View {
        ForEach(choices) { choice in
            Button { open(choice, nil) } label: {
                conversationLabel(choice)
            }
        }
    }

    private func conversationLabel(_ choice: Choice) -> some View {
        HStack(spacing: 8) {
            ConversationIcon(choice: choice)
            Text(choice.name).lineLimit(2).multilineTextAlignment(.leading)
        }
    }
}

private struct PeopleList: View {
    @EnvironmentObject private var model: WatchModel
    @Binding var path: [Route]
    @State private var search = ""

    var body: some View {
        List {
            if model.participants.isEmpty { Text("No other members") }
            ForEach(model.participants.filter { search.isEmpty || $0.name.localizedCaseInsensitiveContains(search) }) { person in
                Button { path.append(.contact(person)) } label: {
                    HStack(spacing: 8) {
                        Avatar(choice: person, size: 32)
                        Text(person.name).lineLimit(2)
                    }
                }
            }
        }
        .navigationTitle("People")
        .searchable(text: $search, prompt: "Name")
        .task(id: model.channel?.id) { await model.resolvePeople() }
    }
}

private struct ContactCard: View {
    let person: Choice
    @Binding var path: [Route]
    @EnvironmentObject private var model: WatchModel
    @State private var tint = Theme.surface
    @State private var opening = false
    @State private var failed = false

    private var canMessage: Bool {
        model.channel?.directPeer != person.id &&
            !(model.channel?.channelIcon == .messageCircle && model.participants.count == 1)
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 8) {
                Avatar(choice: person, size: canMessage ? 76 : 98) { image in
                    tint = Self.sample(image)
                }
                Text(person.name).font(.headline).multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                if canMessage {
                    Button {
                        opening = true
                    } label: {
                        if opening { ProgressView() }
                        else { Label("Message", systemImage: "message.fill") }
                    }
                    .disabled(opening)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .background {
            LinearGradient(colors: [tint, tint.opacity(0.55), .black], startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
        }
        .task(id: opening) {
            guard opening else { return }
            defer { opening = false }
            do {
                let dm = try await model.directConversation(with: person)
                guard !Task.isCancelled, path.last == .contact(person) else { return }
                path = Array(path.prefix { route in
                    if case .conversation = route { return false }
                    return true
                }) + [.conversation(dm.id)]
            } catch {
                if !Task.isCancelled { failed = true }
            }
        }
        .alert("Couldn’t open this conversation", isPresented: $failed) { Button("OK") {} }
    }

    private static func sample(_ image: UIImage) -> Color {
        guard let cg = image.cgImage else { return Theme.surface }
        var pixel = [UInt8](repeating: 0, count: 4)
        let drawn = pixel.withUnsafeMutableBytes { bytes -> Bool in
            guard let context = CGContext(data: bytes.baseAddress, width: 1, height: 1, bitsPerComponent: 8,
                                          bytesPerRow: 4, space: CGColorSpaceCreateDeviceRGB(),
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return false }
            context.interpolationQuality = .high
            context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
            return true
        }
        guard drawn, pixel[3] > 0 else { return Theme.surface }
        let scale = 0.62 / Double(max(1, pixel[0], pixel[1], pixel[2]))
        return Color(red: Double(pixel[0]) * scale, green: Double(pixel[1]) * scale, blue: Double(pixel[2]) * scale)
    }
}

/// Matches the mobile DmHeaderCluster positions in its 60-point inner circle.
private struct ParticipantCluster: View {
    let people: [Choice]

    private var positions: [(CGFloat, CGFloat, CGFloat)] {
        switch people.count {
        case 2: return [(0.355, 0.355, 0.58), (0.709, 0.709, 0.38)]
        case 3: return [(0.36, 0.34, 0.50), (0.38, 0.78, 0.34), (0.736, 0.622, 0.40)]
        default: return [(0.35, 0.34, 0.50), (0.745, 0.34, 0.25),
                         (0.35, 0.76, 0.30), (0.706, 0.678, 0.39)]
        }
    }

    var body: some View {
        if people.count == 1 {
            Avatar(choice: people.first, size: 34)
        } else {
            ZStack {
                ForEach(people.prefix(4).indices, id: \.self) { index in
                    let (x, y, diameter) = positions[index]
                    Avatar(choice: people[index], size: 32 * diameter)
                        .position(x: 1 + 32 * x, y: 1 + 32 * y)
                }
            }
            .frame(width: 34, height: 34)
            .background(.black, in: Circle())
            .overlay(Circle().stroke(.white.opacity(0.12), lineWidth: 1))
        }
    }
}

/// Keep the channel header and composer visible as messages scroll.
private struct Conversation: View {
    @Binding var path: [Route]
    @EnvironmentObject private var model: WatchModel

    @State private var selectedID: String?
    private var connected: Bool { model.status == .connected }

    private var statusText: String {
        switch model.status {
        case .notPaired: "Not paired"
        case .connecting: "Connecting…"
        case .connected: "Connected"
        case .disconnected: "Disconnected"
        case .failed(let why): "Can't connect: \(why)"
        }
    }

    var body: some View {
        ScrollViewReader { scroll in
            ScrollView {
                LazyVStack(spacing: 6) {
                    if !connected {
                        Text(statusText).font(.footnote).foregroundStyle(Theme.muted).multilineTextAlignment(.center)
                    }
                    if model.lines.isEmpty, connected || model.status == .notPaired {
                        Text(model.status == .notPaired ? "On your phone, open Buzz, then Settings, then Pair watch" : "No messages yet")
                            .font(.footnote)
                            .foregroundStyle(Theme.muted)
                            .multilineTextAlignment(.center)
                            .padding(.top, 12)
                    }
                    if let id = selectedID ?? model.focusID, !model.lines.contains(where: { $0.id == id }) {
                        Text("Selected message unavailable").font(.footnote).id(id)
                    }
                    ForEach(model.lines) { line in
                        let bubble = Bubble(line: line) { path.append(.picture($0)) }
                            .overlay(alignment: .leading) {
                                if selectedID == line.id { Capsule().fill(Color.accentColor).frame(width: 3) }
                            }
                            .id(line.id)
                        if model.channel?.forum == true {
                            bubble
                        } else {
                            bubble
                                .onLongPressGesture { path.append(.actions(line.target, model.actionSession, UUID())) }
                                .accessibilityAction(named: "React or reply") {
                                    path.append(.actions(line.target, model.actionSession, UUID()))
                                }
                        }
                    }
                    ForEach(model.savedReplies, id: \.self) { destination in
                        SavedReply(destination: destination, path: $path)
                    }
                    if let busy = model.busy {
                        TypingBubble()
                            .accessibilityLabel(busy)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    Color.clear.frame(height: 1).id("end")
                }
                .padding(.horizontal, 4)
            }
            .defaultScrollAnchor(.bottom)
            .task(id: model.focusID) {
                guard let id = model.focusID else { return }
                await Task.yield()
                guard !Task.isCancelled, model.focusID == id else { return }
                selectedID = id
                scroll.scrollTo(id, anchor: .center)
                model.didFocus(id)
            }
            .onChange(of: model.savedReplies) { before, after in
                if after.contains(where: { !before.contains($0) }) { scroll.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: model.lines.count) { _, _ in
                guard model.focusID == nil else { return }
                withAnimation { scroll.scrollTo("end", anchor: .bottom) }
            }
            .onChange(of: model.busy) { _, _ in
                guard model.focusID == nil else { return }
                withAnimation { scroll.scrollTo("end", anchor: .bottom) }
            }
        }
        .conversationBar {
            if model.channel?.forum == true {
                Text("Read-only forum").font(.footnote)
            } else {
                ConversationControls(session: model.actionSession, path: $path)
                    .id(model.actionSession)
                    .frame(maxWidth: .infinity)
                    .padding(.bottom, -18)
            }
        }
        .navigationTitle(model.channel?.name ?? "Buzz")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    if model.participants.count == 1, let person = model.participants.first {
                        path.append(.contact(person))
                    } else {
                        path.append(.people)
                    }
                } label: {
                    if let channel = model.channel, channel.direct && channel.participantCount <= 1 {
                        Avatar(choice: channel, size: 34)
                    } else if !model.participants.isEmpty {
                        ParticipantCluster(people: model.participants)
                    } else if let channel = model.channel {
                        ConversationIcon(choice: channel)
                    }
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(model.channel?.name ?? "Buzz"). \(statusText)")
                .accessibilityHint(model.participants.count == 1 ? "Show profile" : "Show people")
            }

        }
    }
}

private struct SavedReply: View {
    let destination: DraftAddress
    @Binding var path: [Route]
    @EnvironmentObject private var model: WatchModel
    @State private var loading = false
    @State private var failed = false

    var body: some View {
        VStack {
            Text("Saved reply").font(.headline)
            Text(model.drafts[destination]?.text ?? "")
            if let error = model.errors[destination] { Text(error).font(.footnote) }
            Button("Review reply") {
                loading = true
                Task {
                    defer { loading = false }
                    do {
                        let target = try await model.restoreParent(destination)
                        guard case .conversation(let id, _) = path.last, id == destination.channel else { return }
                        path.append(.actions(target, model.actionSession, UUID()))
                    } catch { failed = true }
                }
            }
            Button("Discard reply", role: .destructive) { model.discard(destination) }
        }
        .disabled(loading || model.sending.contains(destination))
        .alert("Original unavailable", isPresented: $failed) { Button("OK") {} }
            message: { Text("Your reply is still saved here.") }
    }
}

private struct MessageActions: View {
    let target: MessageTarget
    let account: UUID
    let presentation: UUID
    let address: DraftAddress
    @Binding var path: [Route]
    @EnvironmentObject private var model: WatchModel
    @State private var quick = QuickReactions().six()
    @State private var more = false
    @State private var sending = false
    @State private var failed = false
    @State private var failureMessage = ""
    @State private var expiredID: String?
    private var route: Route { .actions(target, account, presentation) }

    private func send(reaction: String? = nil, reply: String? = nil, replacing: String? = nil) {
        guard !sending, !model.sending.contains(address) else { return }
        if let reply, reply.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return }
        let destination = address
        let submission = reply.map { model.capture($0, at: destination, session: account) }
        guard account == model.actionSession, path.last == route else {
            if let submission { model.block(submission, at: destination) }
            return
        }
        sending = true
        Task {
            defer { sending = false }
            do {
                if let reaction {
                    try await model.react(reaction, to: target, account: account)
                } else if let submission {
                    try await model.deliver(submission, to: destination, reply: target, replacing: replacing)
                }
                guard account == model.actionSession, path.last == route else { return }
                path.removeLast()
            } catch {
                if submission != nil, model.drafts[destination] != nil { model.errors[destination] = error.localizedDescription }
                guard path.last == route else { return }
                more = false
                expiredID = reply == nil ? nil : model.expiredIDs[destination]
                failureMessage = error.localizedDescription
                failed = true
            }
        }
    }

    var body: some View {
        ScrollView {
            VStack(spacing: 6) {
                LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 6), count: 3), spacing: 6) {
                    ForEach(quick, id: \.self) { glyph in
                        Button { send(reaction: glyph) } label: {
                            Text(glyph).font(.system(size: 25))
                                .frame(maxWidth: .infinity, minHeight: 44)
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
                if model.sending.contains(address) {
                    ProgressView()
                } else if model.drafts[address] != nil {
                    let destination = address
                    TextField("Reply", text: Binding(
                        get: { model.drafts[destination]?.text ?? "" },
                        set: { model.edit(destination, text: $0) }
                    )).onSubmit { send(reply: model.drafts[destination]?.text) }
                    Button("Discard reply", role: .destructive) { model.discard(destination) }
                } else {
                    let reply = TextFieldLink(prompt: Text("Reply")) {
                        HStack(spacing: 6) {
                            Image(systemName: "arrowshape.turn.up.left.fill")
                            Text("Reply")
                        }
                        .font(.headline)
                        .frame(maxWidth: .infinity)
                    } onSubmit: { send(reply: $0) }
                    if #available(watchOS 26, *) {
                        reply.buttonStyle(.glass).tint(nil)
                    } else {
                        reply.buttonStyle(.bordered).tint(nil)
                    }
                }
            }
            .padding(.horizontal, 4)
        }
        .navigationTitle("React")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { more = true } label: { BuzzIcon.smilePlus.glyph(size: 23) }
                    .tint(nil)
                    .accessibilityLabel("More emoji")
                    .disabled(sending)
            }
        }
        .navigationDestination(isPresented: $more) {
            ReactionPicker { send(reaction: $0) }.disabled(sending)
        }
        .disabled(sending)
        .task { quick = await model.frequentEmoji() }
        .alert("Message", isPresented: $failed) {
            if let expiredID {
                Button("Send new copy") { send(reply: model.drafts[address]?.text, replacing: expiredID) }
                Button("Keep draft", role: .cancel) {}
            } else { Button("OK") {} }
        } message: { Text(failureMessage) }
    }
}

private struct ReactionPicker: View {
    let choose: (String) -> Void
    @State private var search = ""
    private struct Catalog: Decodable {
        struct Category: Decodable { let id: String; let emoji: [String] }
        struct Entry: Decodable { let n: String; let u: [String]; let k: [String] }
        let categories: [Category]
        let emoji: [String: Entry]
    }
    private static let catalog: Catalog? = {
        guard let url = Bundle.main.url(forResource: "emoji-data", withExtension: "json"),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(Catalog.self, from: data)
    }()

    var body: some View {
        ScrollView {
            if let catalog = Self.catalog {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 42), spacing: 3)], spacing: 3) {
                    ForEach(catalog.categories, id: \.id) { category in
                        let ids = category.emoji.filter { id in
                            guard let entry = catalog.emoji[id] else { return false }
                            return search.isEmpty || id.localizedCaseInsensitiveContains(search)
                                || entry.n.localizedCaseInsensitiveContains(search)
                                || entry.k.contains { $0.localizedCaseInsensitiveContains(search) }
                        }
                        if !ids.isEmpty {
                            Section {
                                ForEach(ids, id: \.self) { id in
                                    if let entry = catalog.emoji[id], let glyph = entry.u.first {
                                        Button { choose(glyph) } label: {
                                            Text(glyph).font(.system(size: 26))
                                                .frame(maxWidth: .infinity, minHeight: 44)
                                                .contentShape(Rectangle())
                                        }
                                        .buttonStyle(.plain)
                                        .accessibilityLabel(entry.n)
                                    }
                                }
                            } header: {
                                Text(category.id.capitalized).font(.footnote).foregroundStyle(Theme.muted)
                                    .frame(maxWidth: .infinity, alignment: .leading).padding(.horizontal, 8)
                            }
                        }
                    }
                }
            } else { Text("Emoji unavailable") }
        }
        .searchable(text: $search, prompt: "Find emoji")
        .navigationTitle("Emoji")
    }
}

private struct TypingBubble: View {
    @Environment(\.accessibilityReduceMotion) private var reduced
    @Environment(\.scenePhase) private var phase
    @State private var start = Date()

    var body: some View {
        let paused = reduced || phase != .active
        TimelineView(.animation(minimumInterval: 0.05, paused: paused)) { clock in
            let elapsed = max(0, clock.date.timeIntervalSince(start))
            let step = Double(Int(elapsed * 20) % 24) / 24
            HStack(spacing: 2) {
                ForEach(0..<3, id: \.self) { index in
                    let position = step - Double(index) * 0.08 / 1.2
                    let hop = paused ? 0 : max(0, 1 - abs(position - 0.2) / 0.2)
                    Circle().fill(Theme.muted)
                        .frame(width: 7, height: 7)
                        .offset(y: -2 * hop)
                        .opacity(paused ? 1 : 0.4 + 0.6 * hop)
                }
            }
            .frame(height: 24)
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(Theme.surface, in: Capsule())
        }
        .accessibilityElement(children: .ignore)
    }
}

private struct Bubble: View {
    @EnvironmentObject private var model: WatchModel
    let line: Line
    let onView: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(line.media, id: \.self) { item in Thumbnail(item: item, onView: onView) }
            if !line.text.isEmpty {
                Text(line.styled).font(.footnote).foregroundStyle(line.mine ? Color.black : Color.white)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(line.mine ? Theme.outgoing : Theme.surface, in: RoundedRectangle(cornerRadius: 14))
        .frame(maxWidth: .infinity, alignment: line.mine ? .trailing : .leading)
        .padding(line.mine ? .leading : .trailing, 18)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(line.target.spokenLabel(mine: line.mine,
            name: model.senderNames[line.target.author],
            text: line.text, media: line.media))
    }
}

/// A picture in a message; a video shows its preview frame and length, and does not play.
private struct Thumbnail: View {
    let item: Attachment
    let onView: (String) -> Void

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            Color.black
                .frame(height: 84)
                .overlay {
                    RemotePicture(url: item.preview ?? (item.video ? nil : item.url), maxSide: 320) {
                        $0.resizable().scaledToFill()
                    }
                }
                .clipped()
            if item.video {
                Text("▶" + (item.durationSeconds.map { String(format: "  %d:%02d", $0 / 60, $0 % 60) } ?? ""))
                    .font(.caption2)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(.black.opacity(0.6), in: Capsule())
                    .padding(4)
            }
        }
        .clipShape(RoundedRectangle(cornerRadius: 10))
        .onTapGesture { if !item.video { onView(item.url) } }
        .accessibilityLabel(item.video ? "Video" : "Picture")
        .accessibilityAddTraits(item.video ? [] : .isButton)
    }
}

private struct FullPicture: View {
    let url: String
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        ZStack {
            Color.black
            Text("Loading…").foregroundStyle(Theme.muted)
            RemotePicture(url: url, maxSide: 800) { $0.resizable().scaledToFit() }
        }
        .ignoresSafeArea()
        .onTapGesture { dismiss() }
        .accessibilityLabel("Picture")
        .accessibilityHint("Close")
    }
}

/// A list to pick one thing from. `switcher` names the community, on the row that changes it.
private struct Picker: View {
    let title: String
    let choices: [Choice]
    let selected: String?
    var pictures = false
    var switcher: String?
    var onSwitch: () -> Void = {}
    let onPick: (Choice) -> Void
    @State private var search = ""
    private var matches: [Choice] {
        search.isEmpty ? choices : choices.filter { $0.name.localizedCaseInsensitiveContains(search) }
    }

    var body: some View {
        List {
            if let switcher {
                Button(action: onSwitch) {
                    HStack {
                        Text(switcher).lineLimit(1)
                        Spacer()
                        BuzzIcon.chevronDown.glyph(size: 14)
                    }
                    .foregroundStyle(Theme.muted)
                }
                .accessibilityLabel("Community: \(switcher). Change")
            }
            ForEach(matches) { choice in
                Button { onPick(choice) } label: {
                    HStack(spacing: 8) {
                        if pictures { Avatar(choice: choice, size: 26) }
                        else if choice.direct || choice.channelIcon != nil { ConversationIcon(choice: choice) }
                        Text(choice.name).lineLimit(1)
                    }
                    .foregroundStyle(choice.id == selected ? Color.black : Color.white)
                }
                .listRowBackground(RoundedRectangle(cornerRadius: 18).fill(choice.id == selected ? Theme.primary : Theme.surface))
                .accessibilityAddTraits(choice.id == selected ? .isSelected : [])
            }
        }
        .navigationTitle(title)
        .searchable(text: $search)
    }
}

private extension View {
    @ViewBuilder func conversationBar(@ViewBuilder content: () -> some View) -> some View {
        if #available(watchOS 26, *) {
            safeAreaBar(edge: .bottom, content: content)
                .scrollEdgeEffectStyle(.soft, for: .bottom)
        } else {
            safeAreaInset(edge: .bottom) { content().background(.regularMaterial) }
        }
    }
}

/// Emoji or agent selection, dictation and keyboard entry.
private struct ConversationControls: View {
    let session: UUID
    @Binding var path: [Route]
    @EnvironmentObject private var model: WatchModel

    var body: some View {
        let target = model.address(model.channel?.id ?? "")
        VStack(spacing: 4) {
            if model.drafts[target] != nil && !model.sending.contains(target) {
                TextField("Draft", text: Binding(get: { model.drafts[target]?.text ?? "" }, set: { model.edit(target, text: $0) }))
                    .onSubmit { model.submit(model.drafts[target]?.text ?? "", to: target, session: session) }
                    .accessibilityLabel("Edit draft")
            }
            if model.drafts[target] == nil {
                HStack(spacing: 8) {
                    if model.channel?.channelIcon == .messageCircle && model.agents.count == 1 {
                        Button { path.append(.emoji(target, session)) } label: {
                            RoundIcon(icon: .smile, size: 46)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Send emoji")
                    } else {
                        Button { path.append(.agents) } label: {
                            Group {
                                if let agent = model.agent {
                                    Avatar(choice: agent, size: 36)
                                } else {
                                    AgentMark()
                                }
                            }
                            .frame(width: 46, height: 46)
                            .background(Theme.surface, in: Circle())
                            .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Agents")
                        .accessibilityValue(model.agent?.name ?? "No agents")
                    }
                    TextFieldLink(prompt: Text("Dictate or type")) {
                        RoundIcon(icon: .mic, primary: true, size: 54)
                    } onSubmit: { model.submit($0, to: target, session: session) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dictate or type")
                    TextFieldLink(prompt: Text("To \(model.channel?.name ?? "chat")")) {
                        RoundIcon(icon: .keyboard, size: 46)
                    } onSubmit: { model.submit($0, to: target, session: session) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Keyboard")
                }
            } else if model.sending.contains(target) {
                ProgressView()
            } else {
                Button("Discard draft", role: .destructive) { model.discard(target) }
            }
        }
        .disabled(model.sending.contains(target))
        .alert("Message", isPresented: Binding(get: { model.errors[target] != nil }, set: { if !$0 { model.errors[target] = nil } })) {
            if let expiredID = model.expiredIDs[target] {
                Button("Send new copy") {
                    model.submit(model.drafts[target]?.text ?? "", to: target, session: session, replacing: expiredID)
                }
                Button("Keep draft", role: .cancel) {}
            } else { Button("OK") {} }
        } message: { Text(model.errors[target] ?? "") }
    }
}

/// Matches the phone's BuzzAgentIcon on its 24-point canvas.
private struct AgentMark: View {
    var body: some View {
        Canvas { context, _ in
            var outline = Path(roundedRect: CGRect(x: 4.75, y: 7, width: 14.5, height: 13.25), cornerRadius: 4.5)
            outline.move(to: CGPoint(x: 12, y: 7))
            outline.addLine(to: CGPoint(x: 12, y: 2.5))
            for x in [3.25, 20.75] {
                outline.move(to: CGPoint(x: x, y: 11.5))
                outline.addLine(to: CGPoint(x: x, y: 15.75))
            }
            context.stroke(outline, with: .color(.white), style: StrokeStyle(lineWidth: 2, lineCap: .round))
            for x in [9.0, 15.0] {
                context.fill(Path(ellipseIn: CGRect(x: x - 1.4, y: 11.85, width: 2.8, height: 2.8)), with: .color(.white))
            }
        }
        .frame(width: 24, height: 24)
    }
}
