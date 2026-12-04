import SwiftUI

struct ChatRow: Identifiable {
    static let reviewMark = "✓"

    let agentID: String
    let agentName: String
    let chat: Chat
    var showAgentName = false

    var id: String { "\(agentID)/\(chat.id)" }
    var title: String {
        let isBuiltIn = agentID == "codex" || agentID == ClaudeHooks.agentID
        let name = showAgentName || !isBuiltIn ? "\(agentName) · \(chat.title)" : chat.title
        return chat.actionNote.map { "\(name) — \($0)" } ?? name
    }
    var isUnread: Bool { chat.isUnread == true }
    var accessibleTitle: String {
        guard let unread = chat.isUnread else { return title }
        return "\(title) · \(unread ? "Unread" : "Read")"
    }

    func needsReview(in signal: Signal) -> Bool {
        signal == .completed && isUnread
    }

    func icon(for signal: Signal, appearance: NSAppearance, heading: String) -> NSImage? {
        guard let statusIcon = signal.icon(for: appearance, accessibilityDescription: heading,
                                           tintOverride: signal == .completed ? Signal.idle.tint(for: appearance) : nil) else {
            return nil
        }
        let showsDot = isUnread && signal != .completed
        let image = NSImage(size: NSSize(width: 28, height: 18), flipped: false) { _ in
            statusIcon.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            if showsDot {
                NSColor.systemBlue.setFill()
                NSBezierPath(ovalIn: NSRect(x: 22, y: 6.5, width: 5, height: 5)).fill()
            }
            return true
        }
        image.accessibilityDescription = heading
        return image
    }

    var destination: URL? {
        if let destination = chat.destination { return destination }
        return agentID == "codex" ? Self.codexDestination(chatID: chat.id) : nil
    }

    static func codexDestination(chatID: String) -> URL? {
        guard UUID(uuidString: chatID) != nil else { return nil }
        return URL(string: "codex://threads/\(chatID)")
    }
}

struct ChatSection: Identifiable {
    let signal: Signal
    let rows: [ChatRow]

    var id: String { signal.rawValue }
    var heading: String {
        let name = signal == .completed ? "Ready" : signal.title
        return "\(name) (\(rows.count))"
    }
}

struct ChatList {
    let name = "Tallyglow"
    let heading: String
    let sections: [ChatSection]
    let unavailable: [String]
    let reviewSummary: String?

    init(dashboard: Dashboard?, maximumChats: Int = AgentSettings.defaultChatLimit) {
        if let dashboard {
            heading = dashboard.agents.isEmpty ? "No agents connected" : "No recent chats"
            unavailable = dashboard.agents.filter { $0.snapshot == nil }.map(\.name)
            reviewSummary = dashboard.reviewSummary
            let questions = Self.section(.questions, dashboard: dashboard, chats: \.questions)
            let working = Self.section(.working, dashboard: dashboard, chats: \.working)
            let ready = Self.section(.completed, dashboard: dashboard, chats: \.completed)
            let recent = Self.prioritize(questions: questions, working: working, ready: ready, limit: maximumChats)
            let available = ready.rows.first?.isUnread == true ? [questions, ready, working] : [questions, working, ready]
            sections = Self.includeBothAgents(in: recent, available: available)
        } else {
            heading = "Checking agents…"
            unavailable = []
            sections = []
            reviewSummary = nil
        }
    }

    var statusMessage: String? {
        guard !unavailable.isEmpty else { return nil }
        return "Status unavailable: \(unavailable.joined(separator: ", "))"
    }

    func prefixSections(_ count: Int) -> [ChatSection] {
        Self.includeBothAgents(in: Self.limit(sections, to: count), available: sections)
    }

    static func firstUnreadDestination(in dashboard: Dashboard) -> URL? {
        section(.completed, dashboard: dashboard, chats: \.completed)
            .rows.lazy.prefix(while: \.isUnread).compactMap(\.destination).first
    }

    static func adjacentDestination(to selected: URL?, in dashboard: Dashboard, limit: Int, backwards: Bool) -> URL? {
        let rows = dashboard.agents.first { $0.id == "codex" }?.snapshot
        guard let rows else { return nil }
        let recent = (rows.questions + rows.working + rows.completed).sorted {
            if $0.activityAt == $1.activityAt { return $0.id < $1.id }
            return $0.activityAt > $1.activityAt
        }.lazy.compactMap { ChatRow.codexDestination(chatID: $0.id) }.prefix(limit)
        let destinations = Array(recent)
        guard !destinations.isEmpty else { return nil }
        guard let selected, let current = destinations.firstIndex(of: selected) else {
            return backwards ? destinations.last : destinations.first
        }
        guard destinations.count > 1 else { return nil }
        let offset = backwards ? destinations.count - 1 : 1
        return destinations[(current + offset) % destinations.count]
    }

    private static func prioritize(questions: ChatSection, working: ChatSection, ready: ChatSection, limit: Int) -> [ChatSection] {
        guard limit > 0, ready.rows.first?.isUnread == true else {
            return Self.limit([questions, working, ready], to: limit)
        }
        // Keep at least one ready result accessible alongside questions when the menu has room for both.
        let pending = Array(questions.rows.prefix(limit > 1 ? limit - 1 : limit))
        let unread = Array(ready.rows.prefix(while: \.isUnread).prefix(limit - pending.count))
        let active = Array(working.rows.prefix(limit - pending.count - unread.count))
        let otherReady = ready.rows.drop(while: \.isUnread).prefix(limit - pending.count - unread.count - active.count)
        return [
            ChatSection(signal: .questions, rows: pending),
            ChatSection(signal: .completed, rows: unread + otherReady),
            ChatSection(signal: .working, rows: active)
        ].filter { !$0.rows.isEmpty }
    }

    private static func limit(_ sections: [ChatSection], to count: Int) -> [ChatSection] {
        var remaining = max(0, count)
        return sections.compactMap { section in
            guard remaining > 0, !section.rows.isEmpty else { return nil }
            let rows = Array(section.rows.prefix(remaining))
            remaining -= rows.count
            return ChatSection(signal: section.signal, rows: rows)
        }
    }

    private static func includeBothAgents(in recent: [ChatSection], available: [ChatSection]) -> [ChatSection] {
        let visible = recent.flatMap(\.rows)
        guard visible.count > 1 else { return recent }
        let all = available.flatMap(\.rows)
        let representatives = ["codex", ClaudeHooks.agentID].compactMap { agentID in
            visible.first { $0.agentID == agentID } ?? all.first { $0.agentID == agentID }
        }
        guard representatives.count == 2 else { return recent }
        let required = Set(representatives.map(\.id))
        var included = Set(visible.map(\.id))
        let missing = required.subtracting(included)
        guard !missing.isEmpty else { return recent }

        // Keep a direct entry for each built-in agent within the user's existing limit.
        for row in visible.reversed().filter({ !required.contains($0.id) }).prefix(missing.count) {
            included.remove(row.id)
        }
        included.formUnion(missing)
        return available.compactMap { section in
            let rows = section.rows.filter { included.contains($0.id) }
            return rows.isEmpty ? nil : ChatSection(signal: section.signal, rows: rows)
        }
    }

    private static func section(_ signal: Signal, dashboard: Dashboard, chats: KeyPath<Snapshot, [Chat]>) -> ChatSection {
        let rows = dashboard.agents.flatMap { agent in
            (agent.snapshot?[keyPath: chats] ?? []).map { chat in
                ChatRow(agentID: agent.id, agentName: agent.name, chat: chat, showAgentName: dashboard.agents.count > 1)
            }
        }
        return ChatSection(signal: signal, rows: rows.sorted { first, second in
            if signal == .completed && first.isUnread != second.isUnread { return first.isUnread }
            if first.chat.activityAt == second.chat.activityAt { return first.id < second.id }
            return first.chat.activityAt > second.chat.activityAt
        })
    }
}

final class ChatHover: NSObject {
    private weak var button: NSButton?
    private var panel: NSPanel?
    private var timer: Timer?
    private var list = ChatList(dashboard: nil)
    private var menuOpen = false

    func attach(to button: NSButton) {
        self.button = button
        let tracking = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                      owner: self, userInfo: nil)
        button.addTrackingArea(tracking)
    }

    func update(_ list: ChatList) {
        self.list = list
        if panel?.isVisible == true { show() }
    }

    func setMenuOpen(_ open: Bool) {
        menuOpen = open
        if open { hide() }
    }

    @objc func mouseEntered(with event: NSEvent) {
        guard !menuOpen else { return }
        timer?.invalidate()
        let newTimer = Timer(timeInterval: 0.18, repeats: false) { [weak self] _ in self?.show() }
        timer = newTimer
        RunLoop.main.add(newTimer, forMode: .common)
    }

    @objc func mouseExited(with event: NSEvent) { hide() }

    func hide() {
        timer?.invalidate()
        timer = nil
        panel?.orderOut(nil)
    }

    private func show() {
        guard !menuOpen, let button, let window = button.window,
              let screen = window.screen ?? NSScreen.main else { return }
        let anchor = window.convertToScreen(button.convert(button.bounds, to: nil))
        guard anchor.contains(NSEvent.mouseLocation) else { return }

        let popup = panel ?? makePanel()
        let visible = screen.visibleFrame
        let width = min(356, visible.width - 16)
        let limit = max(1, Int((visible.height - 140) / 24))
        let content = NSHostingView(rootView: HoverChatList(list: list, limit: limit, width: width))
        popup.contentView = content
        let height = content.fittingSize.height
        let x = min(max(anchor.midX - width / 2, visible.minX + 8), visible.maxX - width - 8)
        let y = max(visible.minY + 6, anchor.minY - height - 5)
        popup.setFrame(CGRect(x: x, y: y, width: width, height: height), display: true)
        popup.orderFrontRegardless()
    }

    private func makePanel() -> NSPanel {
        let popup = NSPanel(contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
                            backing: .buffered, defer: true)
        popup.level = .popUpMenu
        popup.ignoresMouseEvents = true
        popup.backgroundColor = .clear
        popup.isOpaque = false
        popup.hasShadow = true
        popup.hidesOnDeactivate = false
        popup.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel = popup
        return popup
    }
}

struct HoverChatList: View {
    let list: ChatList
    let limit: Int
    let width: CGFloat
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let sections = list.prefixSections(limit)
        let hidden = list.sections.reduce(0) { $0 + $1.rows.count } - sections.reduce(0) { $0 + $1.rows.count }
        VStack(alignment: .leading, spacing: 10) {
            Text(list.reviewSummary ?? list.name).fontWeight(.semibold)
            if list.sections.isEmpty && list.statusMessage == nil {
                Text(list.heading).foregroundStyle(.secondary)
            }
            ForEach(sections) { section in
                VStack(alignment: .leading, spacing: 5) {
                    Text(section.heading).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    ForEach(section.rows) { row in
                        HStack(spacing: 7) {
                            if row.needsReview(in: section.signal) {
                                Text(ChatRow.reviewMark)
                                    .font(.system(size: 16, weight: .semibold))
                                    .foregroundStyle(Color(nsColor: Signal.completed.tintColor(for: appearance)))
                                    .accessibilityHidden(true)
                            } else if let image = row.icon(for: section.signal, appearance: appearance, heading: section.heading) {
                                Image(nsImage: image).accessibilityHidden(true)
                            }
                            Text(row.title)
                                .font(.system(size: 13, weight: .regular))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(row.accessibleTitle)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            if hidden > 0 {
                Text("+\(hidden) more in the menu").font(.caption).foregroundStyle(.secondary)
            }
            if let statusMessage = list.statusMessage {
                Text(statusMessage).font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(13)
        .frame(width: width)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 11))
        .overlay(RoundedRectangle(cornerRadius: 11).strokeBorder(.quaternary))
        .fixedSize(horizontal: false, vertical: true)
    }

    private var appearance: NSAppearance {
        NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
    }
}
