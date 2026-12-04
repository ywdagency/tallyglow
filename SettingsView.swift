import AppKit
import SwiftUI

final class AgentSettingsModel: ObservableObject {
    @Published private(set) var settings: AgentSettings
    @Published private(set) var claudeConnected = false
    @Published var notificationPermission: NotificationPermission = .checking
    @Published private(set) var unavailableShortcuts: Set<ShortcutAction> = []
    @Published var error: String?
    var didChange: (() -> Void)?
    var previewMixedProgress: ((MixedProgressStyle) -> Void)?
    var requestNotificationPermission: (() -> Void)?
    var registerShortcut: ((ShortcutCombination?, ShortcutAction) -> Bool)?

    init() {
        do {
            settings = try AgentSettings.load()
        } catch {
            settings = AgentSettings()
            self.error = "Could not load saved agent settings."
        }
        refreshClaude()
    }

    func refreshClaude() {
        do {
            claudeConnected = try ClaudeHooks().isConnected()
        } catch {
            self.error = (error as? StoreError)?.operation ?? "Could not read Claude Code settings."
        }
    }

    func setClaudeConnected(_ connected: Bool) {
        do {
            let hooks = ClaudeHooks()
            try hooks.setConnected(connected)
            refreshClaude()
            didChange?()
            if !connected { try AgentEvents().clear(agent: ClaudeHooks.agentID) }
        } catch {
            self.error = (error as? StoreError)?.operation ?? "Could not update Claude Code settings."
        }
    }

    func setCodexEnabled(_ enabled: Bool) {
        var updated = settings
        updated.codexEnabled = enabled
        save(updated)
    }

    func setMixedProgressStyle(_ style: MixedProgressStyle) {
        if style != settings.mixedProgressStyle {
            var updated = settings
            updated.mixedProgress = style
            guard save(updated) else { return }
        }
        previewSelectedStyle()
    }

    func previewSelectedStyle() {
        previewMixedProgress?(settings.mixedProgressStyle)
    }

    func setMaximumChats(_ count: Int) {
        guard AgentSettings.chatLimitRange.contains(count) else { return }
        var updated = settings
        updated.chatLimit = count
        save(updated)
    }

    func setQuestionsAlertsEnabled(_ enabled: Bool) {
        var updated = settings
        updated.notifyOnQuestions = enabled
        save(updated)
    }

    func setReadyAlertsEnabled(_ enabled: Bool) {
        var updated = settings
        updated.notifyOnReady = enabled
        save(updated)
    }

    func setShortcutEnabled(_ enabled: Bool, for action: ShortcutAction) {
        var updated = settings
        var preference = updated.shortcut(for: action)
        preference.enabled = enabled
        updated.setShortcut(preference, for: action)
        if save(updated) { restoreShortcut(action) }
    }

    func setShortcut(_ shortcut: ShortcutCombination, for action: ShortcutAction) -> Bool {
        guard registerShortcut?(shortcut, action) == true else { return false }
        var updated = settings
        var preference = updated.shortcut(for: action)
        preference.customCombination = shortcut == action.standard ? nil : shortcut
        updated.setShortcut(preference, for: action)
        guard save(updated) else {
            restoreShortcut(action)
            return false
        }
        unavailableShortcuts.remove(action)
        return true
    }

    func restoreShortcut(_ action: ShortcutAction) {
        let preference = settings.shortcut(for: action)
        let active = preference.enabled ? preference.customCombination ?? action.standard : nil
        if registerShortcut?(active, action) == true {
            unavailableShortcuts.remove(action)
        } else {
            unavailableShortcuts.insert(action)
        }
    }

    func setEnabled(_ enabled: Bool, for agent: CustomAgent) {
        guard let index = settings.custom.firstIndex(where: { $0.id == agent.id }) else { return }
        var updated = settings
        updated.custom[index].enabled = enabled
        save(updated)
    }

    func addAgent(named input: String) throws {
        let name = String(input.trimmingCharacters(in: .whitespacesAndNewlines).prefix(50))
        guard !name.isEmpty else { throw StoreError(operation: "Enter an agent name.") }
        let names = settings.custom.map(\.name) + ["Codex", "Claude Code"]
        guard names.allSatisfy({ $0.localizedCaseInsensitiveCompare(name) != .orderedSame }) else {
            throw StoreError(operation: "An agent with this name already exists.")
        }
        var updated = settings
        updated.custom.append(CustomAgent(id: UUID(), name: name, enabled: true))
        try persist(updated)
    }

    func removeAgent(_ agent: CustomAgent) {
        var updated = settings
        updated.custom.removeAll { $0.id == agent.id }
        guard save(updated) else { return }
        do {
            try AgentEvents().clear(agent: agent.key)
        } catch {
            self.error = (error as? StoreError)?.operation ?? "Could not clear this agent’s saved statuses."
        }
    }

    @discardableResult
    private func save(_ updated: AgentSettings) -> Bool {
        do {
            try persist(updated)
            return true
        } catch {
            self.error = "Could not save agent settings."
            return false
        }
    }

    private func persist(_ updated: AgentSettings) throws {
        _ = try AgentSettings.load()
        try updated.save()
        settings = updated
        didChange?()
    }
}

struct AgentSettingsView: View {
    @ObservedObject var model: AgentSettingsModel
    let fitHeight: (CGFloat) -> Void
    @State private var sheet: SettingsSheet?
    @State private var agentToRemove: CustomAgent?
    @State private var pane: SettingsPane = .agents
    @State private var agentPage = 0
    @State private var shortcutMonitor: Any?
    @State private var recordingAction: ShortcutAction?
    @State private var shortcutProblem: (action: ShortcutAction, message: String)?
    private let agentsPerPage = 3

    private var pageCount: Int { max(1, (model.settings.custom.count + agentsPerPage - 1) / agentsPerPage) }
    private var currentPage: Int { min(agentPage, pageCount - 1) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Picker("Settings tab", selection: $pane) {
                ForEach(SettingsPane.allCases, id: \.self) { pane in
                    Text(pane.rawValue).tag(pane)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            switch pane {
            case .agents: agents
            case .menuBar: menuBar
            case .alerts: alerts
            }
        }
        .padding(.horizontal, 24)
        .padding(.vertical, 18)
        .frame(minWidth: 516, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .background {
            GeometryReader { geometry in
                Color.clear.preference(key: SettingsHeight.self, value: geometry.size.height)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .onPreferenceChange(SettingsHeight.self, perform: fitHeight)
        .onChange(of: pane) { _, selection in
            if selection != .alerts { stopRecordingShortcut() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in
            stopRecordingShortcut()
        }
        .onDisappear { stopRecordingShortcut() }
        .sheet(item: $sheet) { active in
            switch active {
            case .add:
                AddAgentSheet { name in
                    try model.addAgent(named: name)
                    agentPage = pageCount - 1
                    sheet = nil
                }
            case .commands(let agent):
                AgentCommandsSheet(agent: agent)
            }
        }
        .alert("Remove agent?", isPresented: Binding(
            get: { agentToRemove != nil },
            set: { if !$0 { agentToRemove = nil } }
        ), presenting: agentToRemove) { agent in
            Button("Remove", role: .destructive) {
                model.removeAgent(agent)
                agentPage = currentPage
            }
            Button("Cancel", role: .cancel) {}
        } message: { agent in
            Text("This removes \(agent.name) and its status history from Tallyglow.")
        }
        .alert("Tallyglow Settings", isPresented: Binding(
            get: { model.error != nil },
            set: { if !$0 { model.error = nil } }
        )) {
            Button("OK", role: .cancel) { model.error = nil }
        } message: {
            Text(model.error ?? "")
        }
    }

    private var agents: some View {
        VStack(alignment: .leading, spacing: 12) {
            card {
                row("Codex", detail: "Local Codex Desktop chats") {
                    Toggle("Show Codex", isOn: Binding(
                        get: { model.settings.codexEnabled },
                        set: model.setCodexEnabled
                    ))
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                Divider().padding(.leading, 12)
                row("Claude Code", detail: model.claudeConnected
                    ? "Connected · Claude status in the menu bar"
                    : "Local sessions via Claude Code hooks") {
                    Button(model.claudeConnected ? "Disconnect" : "Connect") {
                        model.setClaudeConnected(!model.claudeConnected)
                    }
                    .controlSize(.small)
                }
            }
            Text("Other agents").fontWeight(.semibold)
            card {
                ForEach(model.settings.custom.dropFirst(currentPage * agentsPerPage).prefix(agentsPerPage)) { agent in
                    row(agent.name, detail: agent.enabled ? "Reports status by command" : "Paused") {
                        Toggle("Show \(agent.name)", isOn: Binding(
                            get: { agent.enabled },
                            set: { model.setEnabled($0, for: agent) }
                        ))
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        Button("Commands…") { sheet = .commands(agent) }.controlSize(.small)
                        Button {
                            agentToRemove = agent
                        } label: {
                            Image(systemName: "minus.circle")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("Remove \(agent.name)")
                        .help("Remove agent")
                    }
                    Divider().padding(.leading, 12)
                }
                row("Custom agent", detail: "Report status through hooks or scripts.") {
                    Button("Add Agent…") { sheet = .add }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                }
            }
            if pageCount > 1 {
                HStack(spacing: 8) {
                    Text("Page \(currentPage + 1) of \(pageCount)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Previous") { agentPage = currentPage - 1 }.disabled(currentPage == 0)
                    Button("Next") { agentPage = currentPage + 1 }.disabled(currentPage >= pageCount - 1)
                }
                .controlSize(.small)
            }
        }
    }

    private var menuBar: some View {
        VStack(alignment: .leading, spacing: 14) {
            MixedProgressPicker(selected: model.settings.mixedProgressStyle, select: model.setMixedProgressStyle,
                                preview: model.previewSelectedStyle)
            Text("Chat list").fontWeight(.semibold)
            card {
                row("Maximum chats", detail: "Applies to the menu and hover preview.") {
                    Text(model.settings.maximumChats, format: .number)
                        .monospacedDigit()
                        .accessibilityHidden(true)
                    Stepper("Maximum chats", value: Binding(
                        get: { model.settings.maximumChats },
                        set: model.setMaximumChats
                    ), in: AgentSettings.chatLimitRange)
                    .labelsHidden()
                    .controlSize(.small)
                    .accessibilityValue(Text(model.settings.maximumChats, format: .number))
                }
            }
        }
    }

    private var alerts: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Notifications").fontWeight(.semibold)
            card {
                row("Needs Input", detail: "When an agent needs a reply or approval.") {
                    settingSwitch("Needs Input", isOn: Binding(
                        get: { model.settings.questionsAlertsEnabled }, set: model.setQuestionsAlertsEnabled
                    ))
                }
                Divider().padding(.leading, 12)
                row("Ready", detail: "When a new result is ready to review.") {
                    settingSwitch("Ready", isOn: Binding(
                        get: { model.settings.readyAlertsEnabled }, set: model.setReadyAlertsEnabled
                    ))
                }
                if model.notificationPermission == .needsPermission {
                    Divider().padding(.leading, 12)
                    row("macOS Permission", detail: "Allow Tallyglow to show notifications.") {
                        Button("Enable Notifications") { model.requestNotificationPermission?() }
                            .controlSize(.small)
                    }
                } else if model.notificationPermission == .denied {
                    Divider().padding(.leading, 12)
                    row("macOS Permission", detail: "Enable Tallyglow in System Settings → Notifications.") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Notifications-Settings.extension") {
                            Link("Open Settings", destination: url)
                        }
                    }
                }
            }
            Text("Keyboard Shortcuts").fontWeight(.semibold)
            card {
                ForEach(ShortcutAction.allCases) { action in
                    if action != .firstUnreadResult { Divider().padding(.leading, 12) }
                    shortcutRow(action)
                }
            }
        }
    }

    private func shortcutRow(_ action: ShortcutAction) -> some View {
        let preference = model.settings.shortcut(for: action)
        let label = (preference.customCombination ?? action.standard).label
        let recording = recordingAction == action
        return row(action.title, detail: shortcutDetail(for: action)) {
            if preference.customCombination != nil && recordingAction == nil {
                Button("Reset") {
                    shortcutProblem = model.setShortcut(action.standard, for: action)
                        ? nil : (action, "The default shortcut is unavailable.")
                }
                .controlSize(.small)
                .disabled(!preference.enabled)
            }
            Button(recording ? "Press shortcut…" : label) {
                if recording { stopRecordingShortcut() }
                else { startRecordingShortcut(for: action) }
            }
            .font(.system(.callout, design: .monospaced))
            .controlSize(.small)
            .accessibilityLabel("Change shortcut for \(action.title)")
            .accessibilityValue(recording ? "Recording" : label)
            .disabled(!preference.enabled)
            settingSwitch(action.title, isOn: Binding(
                get: { model.settings.shortcut(for: action).enabled },
                set: { enabled in
                    if recordingAction == action { stopRecordingShortcut() }
                    if shortcutProblem?.action == action { shortcutProblem = nil }
                    model.setShortcutEnabled(enabled, for: action)
                }
            ))
        }
    }

    private func shortcutDetail(for action: ShortcutAction) -> String? {
        if let shortcutProblem, shortcutProblem.action == action { return shortcutProblem.message }
        if recordingAction == action { return "Press F1–F20 or a combination. Esc cancels." }
        if model.unavailableShortcuts.contains(action) { return "This shortcut is unavailable. Choose another." }
        return action == .firstUnreadResult ? "Click a shortcut to change it." : nil
    }

    private func startRecordingShortcut(for action: ShortcutAction) {
        stopRecordingShortcut()
        shortcutProblem = nil
        _ = model.registerShortcut?(nil, action)
        shortcutMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if ShortcutCombination.cancelsRecording(event) {
                stopRecordingShortcut()
            } else if let shortcut = ShortcutCombination.capture(event) {
                if model.setShortcut(shortcut, for: action) {
                    stopRecordingShortcut()
                } else {
                    shortcutProblem = (action, "This shortcut is unavailable. Try another.")
                }
            } else {
                shortcutProblem = (action, "Use F1–F20 or a key with ⌘, ⌃ or ⌥.")
            }
            return nil
        }
        if shortcutMonitor != nil { recordingAction = action }
        else { model.restoreShortcut(action) }
    }

    private func stopRecordingShortcut() {
        guard let shortcutMonitor, let recordingAction else { return }
        NSEvent.removeMonitor(shortcutMonitor)
        self.shortcutMonitor = nil
        self.recordingAction = nil
        shortcutProblem = nil
        model.restoreShortcut(recordingAction)
    }

    private func settingSwitch(_ title: String, isOn: Binding<Bool>) -> some View {
        Toggle(title, isOn: isOn)
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.small)
    }

    private func card<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        VStack(spacing: 0, content: content)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 9))
            .overlay(RoundedRectangle(cornerRadius: 9).strokeBorder(.quaternary))
    }

    private func row<Controls: View>(_ title: String, detail: String?, @ViewBuilder controls: () -> Controls) -> some View {
        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).fontWeight(.semibold).lineLimit(1)
                if let detail { Text(detail).font(.caption).foregroundStyle(.secondary) }
            }
            Spacer(minLength: 8)
            HStack(spacing: 8, content: controls)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
    }
}

private enum SettingsPane: String, CaseIterable {
    case agents = "Agents"
    case menuBar = "Menu Bar"
    case alerts = "Alerts"
}

private struct SettingsHeight: PreferenceKey {
    static let defaultValue: CGFloat = 0

    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

private struct MixedProgressPicker: View {
    let selected: MixedProgressStyle
    let select: (MixedProgressStyle) -> Void
    let preview: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Working indicator").fontWeight(.semibold)
            Text("Choose how the menu bar shows work in progress.")
                .font(.caption)
                .foregroundStyle(.secondary)
            TimelineView(.animation(minimumInterval: 1 / 12, paused: reduceMotion)) { context in
                let appearance = NSAppearance(named: colorScheme == .dark ? .darkAqua : .aqua) ?? NSApp.effectiveAppearance
                HStack(spacing: 8) {
                    ForEach(MixedProgressStyle.allCases) { style in
                        Button { select(style) } label: {
                            VStack(spacing: 6) {
                                Image(nsImage: style.image(appearance: appearance,
                                                           time: context.date.timeIntervalSinceReferenceDate,
                                                           animated: !reduceMotion))
                                    .accessibilityHidden(true)
                                Text(style.title).font(.caption)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 9)
                            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8))
                            .overlay(RoundedRectangle(cornerRadius: 8)
                                .strokeBorder(selected == style ? Color.accentColor : Color.secondary.opacity(0.25)))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityAddTraits(selected == style ? .isSelected : [])
                        .accessibilityHint(style.hint)
                        .help(style.hint)
                    }
                }
            }
            HStack {
                Text(selected.hint).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button("Preview in Menu Bar", action: preview)
                    .controlSize(.small)
            }
        }
    }
}

private enum SettingsSheet: Identifiable {
    case add
    case commands(CustomAgent)

    var id: String {
        switch self {
        case .add: "add"
        case .commands(let agent): agent.key
        }
    }
}

private struct AddAgentSheet: View {
    let add: (String) throws -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var errorMessage: String?
    @FocusState private var focused: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Agent").font(.headline)
            TextField("Agent name", text: $name)
                .focused($focused)
                .onSubmit(submit)
            if let errorMessage {
                Text(errorMessage).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Add Agent", action: submit).keyboardShortcut(.defaultAction)
                    .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(20)
        .frame(width: 360)
        .onAppear { focused = true }
    }

    private func submit() {
        do {
            try add(name)
        } catch {
            errorMessage = (error as? StoreError)?.operation ?? "Could not add the agent."
        }
    }
}

private struct AgentCommandsSheet: View {
    let agent: CustomAgent
    @Environment(\.dismiss) private var dismiss

    private var commands: String {
        let executable = shellQuote(Bundle.main.executableURL?.path ?? CommandLine.arguments[0])
        return [Signal.working, .questions, .completed, .idle].map { signal in
            "\(executable) --report \(agent.key) SESSION_ID \(signal.rawValue)"
        }.joined(separator: "\n")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(agent.name).font(.headline)
            Text("Add each command to its matching hook or script. Use the same SESSION_ID for every event in a session.")
                .foregroundStyle(.secondary)
            ScrollView(.horizontal) {
                Text(commands).font(.system(.caption, design: .monospaced))
                    .fixedSize(horizontal: true, vertical: false)
                    .textSelection(.enabled)
                    .padding(8)
            }
            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6))
            HStack {
                Spacer()
                Button("Copy Commands") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(commands, forType: .string)
                }
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}
