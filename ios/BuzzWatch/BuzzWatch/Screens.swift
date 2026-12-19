import BuzzWatchCore
import SwiftUI

enum Route: Hashable {
    case inbox, messages, newMessage, search, conversation(String)
    case channels, communities, agents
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
                }
            }
            .navigationTitle("Buzz")
            .navigationBarTitleDisplayMode(.inline)
            .navigationDestination(for: Route.self) { route in
                switch route {
                case .inbox, .messages, .search:
                    Directory(route: route, newMessage: { path.append(.newMessage) }) { choice in
                        model.open(choice)
                        path.append(.conversation(choice.id))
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
                case .conversation(let id):
                    if model.channel?.id == id {
                        Conversation(path: $path)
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
                        model.open($0)
                        path = Array(path.dropLast(2)) + [.conversation($0.id)]
                    }
                case .communities:
                    Picker(title: "Community", choices: model.communities, selected: model.community?.id) {
                        model.enter($0)
                        path = []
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
                case .picture(let url): FullPicture(url: url)
                }
            }
        }
        // Leaving a community leaves whatever was open in it.
        .onChange(of: model.community) { old, _ in
            if old != nil { path = [] }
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
    let open: (Choice) -> Void
    @EnvironmentObject private var model: WatchModel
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
            Button { open(item.channel) } label: {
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
            if let items {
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
            } else { ProgressView() }
        }
        .task {
            guard items == nil else { return }
            let result = await model.inbox(allActivity: allActivity)
            guard !Task.isCancelled else { return }
            if allActivity { groups = sections(result) }
            items = result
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
    let newMessage: () -> Void
    let open: (Choice) -> Void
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
                            Button { open(choice) } label: {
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
            Button { open(choice) } label: {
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
                VStack(spacing: 6) {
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
                    ForEach(model.lines) { line in
                        Bubble(line: line) { path.append(.picture($0)) }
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
            .onChange(of: model.lines.count) { _, _ in withAnimation { scroll.scrollTo("end", anchor: .bottom) } }
            .onChange(of: model.busy) { _, _ in withAnimation { scroll.scrollTo("end", anchor: .bottom) } }
        }
        .conversationBar {
            ConversationControls(path: $path)
                .frame(maxWidth: .infinity)
                .padding(.bottom, -18)
        }
        .navigationTitle(model.channel?.name ?? "Buzz")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button { path.append(.channels) } label: {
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
                .accessibilityHint("Change channel")
            }

        }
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
        .accessibilityLabel((line.mine ? "You: " : "Agent: ") + line.text)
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

/// Agent selection, dictation and keyboard entry.
private struct ConversationControls: View {
    @Binding var path: [Route]
    @EnvironmentObject private var model: WatchModel

    var body: some View {
        let target = model.channel?.id ?? ""
        let draft = model.drafts[target] ?? ""
        VStack(spacing: 4) {
            if !draft.isEmpty && !model.sending.contains(target) {
                TextField("Draft", text: Binding(get: { model.drafts[target] ?? "" }, set: { model.drafts[target] = $0 }))
                    .onSubmit { model.submit(model.drafts[target] ?? "", to: target) }
                    .accessibilityLabel("Edit draft")
            }
            if draft.isEmpty {
                HStack(spacing: 8) {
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
                    TextFieldLink(prompt: Text("Dictate or type")) {
                        RoundIcon(icon: .mic, primary: true, size: 54)
                    } onSubmit: { model.submit($0, to: target) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Dictate or type")
                    TextFieldLink(prompt: Text("To \(model.channel?.name ?? "chat")")) {
                        RoundIcon(icon: .keyboard, size: 46)
                    } onSubmit: { model.submit($0, to: target) }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Keyboard")
                }
            } else if model.sending.contains(target) {
                ProgressView()
            } else {
                Button("Discard draft", role: .destructive) { model.drafts[target] = nil }
            }
        }
        .disabled(model.sending.contains(target))
        .alert("Message", isPresented: Binding(get: { model.deliveryError != nil }, set: { if !$0 { model.deliveryError = nil } })) {
            Button("OK") {}
        } message: { Text(model.deliveryError ?? "") }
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
