import AppKit
import SwiftUI

extension Signal {
    var title: String {
        switch self {
        case .questions: "Needs input"
        case .working: "Working"
        case .completed: "All tasks complete"
        case .idle: "Idle"
        }
    }

    func icon(for appearance: NSAppearance, accessibilityDescription: String, tintOverride: UInt32? = nil) -> NSImage? {
        // Lucide glyphs. See Lucide-LICENSE.txt.
        let shapes: String
        switch self {
        case .questions:
            shapes = #"<path d="M2.992 16.342a2 2 0 0 1 .094 1.167l-1.065 3.29a1 1 0 0 0 1.236 1.168l3.413-.998a2 2 0 0 1 1.099.092 10 10 0 1 0-4.777-4.719"/><path d="M9.09 9a3 3 0 0 1 5.83 1c0 2-3 3-3 3"/><path d="M12 17h.01"/>"#
        case .working:
            shapes = #"<path d="m7 11 2-2-2-2"/><path d="M11 13h4"/><rect width="18" height="18" x="3" y="3" rx="2" ry="2"/>"#
        case .completed:
            shapes = #"<circle cx="12" cy="12" r="10"/><path d="m9 12 2 2 4-4"/>"#
        case .idle:
            shapes = #"<path d="M18 5h4"/><path d="M20 3v4"/><path d="M20.985 12.486a9 9 0 1 1-9.473-9.472c.405-.022.617.46.402.803a6 6 0 0 0 8.268 8.268c.344-.215.825-.004.803.401"/>"#
        }
        let stroke = String(format: "#%06X", tintOverride ?? tint(for: appearance))
        let svg = """
            <svg xmlns="http://www.w3.org/2000/svg" width="18" height="18" viewBox="0 0 24 24"
                 fill="none" stroke="\(stroke)" stroke-width="2.25" stroke-linecap="round" stroke-linejoin="round">
              \(shapes)
            </svg>
            """
        let image = NSImage(data: Data(svg.utf8))
        image?.accessibilityDescription = accessibilityDescription
        return image
    }
}

final class MenuBarDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let monitor = DispatchQueue(label: "local.tallyglow.monitor", qos: .utility)
    private let statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
    private let chatMenu = NSMenu()
    private let hover = ChatHover()
    private let configuration = AgentSettingsModel()
    private let notifications = AgentNotifications()
    private let shortcuts = ChatShortcuts()
    private var settingsWindow: NSWindow?
    private var timer: Timer?
    private var animationTimer: Timer?
    private var iconPreviewTimer: Timer?
    private var iconPreview: MixedProgressStyle?
    private var refreshing = false
    private var refreshAgain = false
    private var shortcutAfterRefresh: ShortcutAction?
    private var selectedChat: URL?
    private var chatOpenRequest = 0
    private var current: Dashboard?

    func applicationDidFinishLaunching(_ notification: Notification) {
        configureStatusItem()
        configuration.didChange = { [weak self] in
            guard let self else { return }
            self.updateIndicatorViews()
            self.refresh()
        }
        configuration.previewMixedProgress = { [weak self] style in self?.previewIcon(style) }
        configuration.requestNotificationPermission = { [weak self] in self?.notifications.requestPermission() }
        configuration.registerShortcut = { [weak self] combination, action in
            self?.shortcuts.setCombination(combination, for: action) ?? false
        }
        notifications.permissionChanged = { [weak self] permission in self?.configuration.notificationPermission = permission }
        notifications.permissionRequestFailed = { [weak self] in
            self?.configuration.error = "macOS could not enable notifications for Tallyglow."
        }
        notifications.openChat = { [weak self] url, _ in
            if let url { self?.openChat(at: url) }
            else { self?.showChatMenu() }
        }
        notifications.start()
        shortcuts.onPress = { [weak self] action in self?.runShortcut(action) }
        ShortcutAction.allCases.forEach(configuration.restoreShortcut)
        NSWorkspace.shared.notificationCenter.addObserver(
            self, selector: #selector(accessibilityOptionsChanged(_:)),
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        updateIndicators()
        refresh()
        timer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            self?.refresh()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openSettings()
        return false
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        notifications.refreshPermission()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        guard menu === chatMenu else { return }
        menu.removeAllItems()
        let list = chatList
        menu.addItem(.sectionHeader(title: list.reviewSummary ?? list.name))
        if list.sections.isEmpty && list.statusMessage == nil {
            menu.addItem(NSMenuItem(title: list.heading, action: nil, keyEquivalent: ""))
        }
        for section in list.sections {
            menu.addItem(.separator())
            addSection(section, to: menu)
        }
        if let statusMessage = list.statusMessage {
            menu.addItem(.separator())
            menu.addItem(NSMenuItem(title: statusMessage, action: nil, keyEquivalent: ""))
        }
        menu.addItem(.separator())
        menu.addItem(action("Settings…", #selector(openSettings), key: ","))
        if configuration.settings.codexEnabled { menu.addItem(action("Open Codex", #selector(openCodex))) }
        if current?.agents.contains(where: { $0.id == ClaudeHooks.agentID }) == true {
            menu.addItem(action("Open Claude", #selector(openClaude)))
        }
        menu.addItem(action("Quit Tallyglow", #selector(quit), key: "q"))
        refresh()
    }

    func menuWillOpen(_ menu: NSMenu) {
        guard menu === chatMenu else { return }
        hover.setMenuOpen(true)
        stopIconPreview()
    }

    func menuDidClose(_ menu: NSMenu) {
        guard menu === chatMenu else { return }
        hover.setMenuOpen(false)
    }

    private func refresh() {
        guard !refreshing else {
            refreshAgain = true
            return
        }
        refreshing = true
        let settings = configuration.settings
        monitor.async {
            let claudeConnected = (try? ClaudeHooks().isConnected()) == true
            let result = Dashboard.read(settings: settings, claudeConnected: claudeConnected)
            DispatchQueue.main.async {
                self.refreshing = false
                self.applyDashboard(result)
                self.notifications.update(result, settings: self.configuration.settings)
                if let action = self.shortcutAfterRefresh {
                    self.shortcutAfterRefresh = nil
                    self.openChat(for: action, in: result)
                }
                if self.refreshAgain {
                    self.refreshAgain = false
                    self.refresh()
                }
            }
        }
    }

    private func configureStatusItem() {
        statusItem.autosaveName = "CodexStatus"
        chatMenu.delegate = self
        statusItem.menu = chatMenu
        if let button = statusItem.button {
            button.imageScaling = .scaleNone
            hover.attach(to: button)
        }
    }

    private func applyDashboard(_ dashboard: Dashboard) {
        current = dashboard
        updateIndicatorViews()
    }

    private func dashboardTitle(_ dashboard: Dashboard?) -> String {
        guard let dashboard else { return "Checking agents…" }
        if dashboard.agents.isEmpty { return "No agents connected" }
        if let review = dashboard.reviewSummary {
            switch dashboard.signal {
            case .questions: return "Needs input · \(review)"
            case .working: return "Working · \(review)"
            default: return review
            }
        }
        return dashboard.signal?.title ?? "Agent status unavailable"
    }

    private var chatList: ChatList {
        ChatList(dashboard: current, maximumChats: configuration.settings.maximumChats)
    }

    private func updateIndicatorViews() {
        updateIndicators()
        hover.update(chatList)
    }

    private func displayedStyle(for dashboard: Dashboard?) -> MixedProgressStyle? {
        let style = configuration.settings.mixedProgressStyle
        guard dashboard?.signal == .working, style != .off else { return nil }
        if dashboard?.hasMixedProgress == true || style.isAnimated { return style }
        return nil
    }

    private func updateIndicators() {
        guard let button = statusItem.button else { return }
        button.title = iconPreview == nil ? "" : "Preview"
        button.imagePosition = iconPreview == nil ? .imageOnly : .imageLeading
        let title = iconPreview.map { "Previewing \($0.title)" } ?? dashboardTitle(current)
        button.setAccessibilityLabel("Tallyglow, \(title)")
        setAnimationRunning(renderStatusImage())
    }

    @discardableResult
    private func renderStatusImage() -> Bool {
        guard let button = statusItem.button else { return false }
        let appearance = button.effectiveAppearance
        let animationAllowed = !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let separated = current?.menuBarDashboards
        let primary = separated?.primary
        let claude = separated?.claude
        let primaryMark: AgentStatusMark? = configuration.settings.codexEnabled ? .gpt : nil
        let primaryStyle = iconPreview ?? displayedStyle(for: primary)
        let claudeStyle = displayedStyle(for: claude)
        var images: [NSImage] = []
        if let claude, let image = statusImage(for: claude, mark: .claude, style: claudeStyle,
                                               appearance: appearance, animationAllowed: animationAllowed) {
            images.append(image)
        }
        if claude == nil || primary?.agents.isEmpty == false || iconPreview != nil,
           let image = statusImage(for: primary, mark: primaryMark, style: primaryStyle,
                                   appearance: appearance, animationAllowed: animationAllowed, preview: iconPreview != nil) {
            images.append(image)
        }
        button.image = AgentStatusMark.join(images)
        return animationAllowed && (primaryStyle?.isAnimated == true || claudeStyle?.isAnimated == true)
    }

    private func statusImage(for dashboard: Dashboard?, mark: AgentStatusMark?, style: MixedProgressStyle?,
                             appearance: NSAppearance, animationAllowed: Bool, preview: Bool = false) -> NSImage? {
        let mixed = dashboard?.hasMixedProgress == true
        let animated = style?.isAnimated == true && animationAllowed
        let icon: NSImage?
        if let style, animated || preview || mixed {
            icon = style.image(appearance: appearance, time: Date().timeIntervalSinceReferenceDate,
                               animated: animated, hasReadyResults: preview || mixed)
        } else {
            icon = (dashboard?.signal ?? .idle).icon(for: appearance, accessibilityDescription: dashboardTitle(dashboard))
        }
        guard let icon else { return nil }
        let badged = ReadyBadge.image(over: icon, count: dashboard?.unreadReadyCount ?? 0, appearance: appearance)
        return mark?.image(beside: badged, appearance: appearance) ?? badged
    }

    private func previewIcon(_ style: MixedProgressStyle) {
        iconPreviewTimer?.invalidate()
        iconPreview = style
        updateIndicators()
        let timer = Timer(timeInterval: 3, repeats: false) { [weak self] _ in self?.stopIconPreview() }
        iconPreviewTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func stopIconPreview() {
        iconPreviewTimer?.invalidate()
        iconPreviewTimer = nil
        guard iconPreview != nil else { return }
        iconPreview = nil
        updateIndicators()
    }

    private func setAnimationRunning(_ running: Bool) {
        if running && animationTimer == nil {
            let timer = Timer(timeInterval: 1 / 12, repeats: true) { [weak self] _ in
                self?.renderStatusImage()
            }
            timer.tolerance = 0.015
            animationTimer = timer
            RunLoop.main.add(timer, forMode: .common)
        } else if !running {
            animationTimer?.invalidate()
            animationTimer = nil
        }
    }

    @objc private func accessibilityOptionsChanged(_ notification: Notification) { updateIndicators() }

    private func addSection(_ section: ChatSection, to menu: NSMenu) {
        menu.addItem(.sectionHeader(title: section.heading))
        let appearance = statusItem.button?.effectiveAppearance ?? NSApp.effectiveAppearance
        for row in section.rows {
            let title = row.title.count > 64 ? String(row.title.prefix(63)) + "…" : row.title
            let needsReview = row.needsReview(in: section.signal)
            let displayedTitle = needsReview ? "\(ChatRow.reviewMark)  \(title)" : title
            let destination = row.destination
            let entry = destination != nil
                ? action(displayedTitle, #selector(openChat(_:)))
                : NSMenuItem(title: displayedTitle, action: nil, keyEquivalent: "")
            let pointSize = NSFont.menuFont(ofSize: 0).pointSize
            let label = NSMutableAttributedString(string: displayedTitle, attributes: [
                .font: NSFont.systemFont(ofSize: pointSize, weight: .regular)
            ])
            if needsReview {
                // The mark is in the visible title so macOS menu image preferences cannot hide it.
                label.addAttributes([
                    .font: NSFont.systemFont(ofSize: pointSize + 1, weight: .semibold),
                    .foregroundColor: Signal.completed.tintColor(for: appearance)
                ], range: NSRange(location: 0, length: ChatRow.reviewMark.utf16.count))
            } else {
                entry.image = row.icon(for: section.signal, appearance: appearance, heading: section.heading)
            }
            entry.attributedTitle = label
            entry.representedObject = destination
            entry.toolTip = row.accessibleTitle
            menu.addItem(entry)
        }
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let item = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        item.target = self
        return item
    }

    @objc private func openChat(_ sender: NSMenuItem) {
        if let url = sender.representedObject as? URL { openChat(at: url) }
    }

    private func runShortcut(_ action: ShortcutAction) {
        if action != .firstUnreadResult, let current {
            openChat(for: action, in: current)
        } else {
            shortcutAfterRefresh = action
            refresh()
        }
    }

    private func openChat(for action: ShortcutAction, in dashboard: Dashboard) {
        let destination: URL?
        switch action {
        case .firstUnreadResult:
            destination = ChatList.firstUnreadDestination(in: dashboard)
        case .previousChat, .nextChat:
            destination = ChatList.adjacentDestination(to: selectedChat, in: dashboard,
                                                       limit: configuration.settings.maximumChats,
                                                       backwards: action == .previousChat)
        }
        if let destination { openChat(at: destination) }
    }

    private func openChat(at url: URL) {
        switch url.scheme {
        case "codex": openCodexChat(at: url)
        case "claude": openClaudeSession(at: url)
        case ClaudeDesktopSessions.resumeScheme: copyResumeCommand(for: url)
        default: return
        }
    }

    private func openClaudeSession(at url: URL) {
        guard url.host == "code", url.path == "/continue",
              let session = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?
                .first(where: { $0.name == "session" })?.value,
              ClaudeDesktopSessions.isSessionID(session) else { return }
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: ClaudeDesktopSessions.bundleIdentifier) else { return }
        let configuration = NSWorkspace.OpenConfiguration()
        configuration.activates = true
        workspace.open([url], withApplicationAt: app, configuration: configuration) { [weak self] _, error in
            DispatchQueue.main.async { [weak self] in
                guard let self, error == nil else { return }
                self.markClaudeSessionViewed(leadingTo: url)
            }
        }
    }

    private func copyResumeCommand(for url: URL) {
        guard let command = ClaudeDesktopSessions.resumeCommand(for: url) else { return }
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        guard pasteboard.setString(command, forType: .string) else { return }
        markClaudeSessionViewed(leadingTo: url)
    }

    /// A ready result stops counting as unread once Tallyglow has taken the person to it.
    private func markClaudeSessionViewed(leadingTo url: URL) {
        guard let snapshot = current?.agents.first(where: { $0.id == ClaudeHooks.agentID })?.snapshot else { return }
        let sessions = (snapshot.questions + snapshot.working + snapshot.completed)
            .filter { $0.destination == url }.map(\.id)
        guard !sessions.isEmpty else { return }
        monitor.async {
            for session in sessions { try? AgentEvents().markViewed(agent: ClaudeHooks.agentID, session: session) }
            DispatchQueue.main.async { self.refresh() }
        }
    }

    private func openCodexChat(at url: URL) {
        let workspace = NSWorkspace.shared
        guard let app = workspace.urlForApplication(withBundleIdentifier: "com.openai.codex") else { return }
        let previous = selectedChat
        chatOpenRequest += 1
        let request = chatOpenRequest
        selectedChat = url
        workspace.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            DispatchQueue.main.async { [weak self] in
                guard let self, self.chatOpenRequest == request else { return }
                if error != nil {
                    self.selectedChat = previous
                } else {
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.6) { [weak self] in self?.refresh() }
                }
            }
        }
    }

    private func showChatMenu() {
        guard let button = statusItem.button, button.window?.isVisible == true else { return }
        let y = button.isFlipped ? button.bounds.maxY : button.bounds.minY
        chatMenu.popUp(positioning: nil, at: NSPoint(x: 0, y: y), in: button)
    }

    @objc private func openCodex() {
        guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") else { return }
        NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func openClaude() {
        let workspace = NSWorkspace.shared
        guard let url = workspace.urlForApplication(withBundleIdentifier: ClaudeDesktopSessions.bundleIdentifier) else { return }
        workspace.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration())
    }

    @objc private func openSettings() {
        configuration.refreshClaude()
        notifications.refreshPermission()
        if settingsWindow == nil {
            let controller = NSHostingController(rootView: AgentSettingsView(model: configuration) { [weak self] height in
                DispatchQueue.main.async { self?.fitSettingsHeight(height) }
            })
            controller.sizingOptions = [.minSize]
            let window = NSWindow(contentViewController: controller)
            window.title = "Tallyglow Settings"
            window.styleMask = [.titled, .closable]
            window.isReleasedWhenClosed = false
            window.setContentSize(NSSize(width: 516, height: 340))
            window.center()
            settingsWindow = window
        }
        NSApp.activate()
        settingsWindow?.makeKeyAndOrderFront(nil)
    }

    private func fitSettingsHeight(_ height: CGFloat) {
        guard height > 0, let window = settingsWindow else { return }
        let currentFrame = window.frame
        let content = window.contentRect(forFrameRect: currentFrame)
        guard abs(content.height - height) > 1 else { return }
        let target = window.frameRect(forContentRect: CGRect(origin: .zero, size: NSSize(width: content.width, height: ceil(height))))
        let bottom = window.screen?.visibleFrame.minY ?? currentFrame.minY
        window.setFrame(CGRect(x: currentFrame.minX, y: max(bottom, currentFrame.maxY - target.height),
                               width: target.width, height: target.height), display: true)
    }

    @objc private func quit() { NSApplication.shared.terminate(nil) }
}

let arguments = Array(CommandLine.arguments.dropFirst())
if arguments.first == "--status" {
    do {
        let dashboard = Dashboard.read(settings: try AgentSettings.load(), claudeConnected: (try? ClaudeHooks().isConnected()) == true)
        print("\(dashboard.signal?.rawValue ?? "unavailable") questions=\(dashboard.count(.questions)) working=\(dashboard.count(.working))")
    } catch {
        fputs(error.localizedDescription + "\n", stderr)
        exit(EXIT_FAILURE)
    }
} else if arguments.first == "--claude-hook" {
    // Monitoring failures must never block or influence the agent's hook decision.
    if let input = try? ClaudeHooks.readPayload(from: .standardInput) { try? ClaudeHooks.receive(input) }
} else if arguments.first == "--report" {
    do {
        guard (4...5).contains(arguments.count), let status = Signal(rawValue: arguments[3]),
              let id = UUID(uuidString: arguments[1]) else {
            throw StoreError(operation: "Usage: --report <agent-id> <session-id> <working|questions|completed|idle> [session title]")
        }
        if let agent = try AgentSettings.load().custom.first(where: { $0.id == id && $0.enabled }) {
            try AgentEvents().report(agent: agent.key, session: arguments[2], signal: status, label: arguments.count == 5 ? arguments[4] : nil)
        }
    } catch {
        fputs(error.localizedDescription + "\n", stderr)
        exit(EXIT_FAILURE)
    }
} else {
    let app = NSApplication.shared
    let delegate = MenuBarDelegate()
    app.setActivationPolicy(.accessory)
    app.delegate = delegate
    app.run()
}
