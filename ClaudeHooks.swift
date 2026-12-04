import Foundation

struct ClaudeHooks {
    static let agentID = "claude-code"
    private static let commandMarker = " # CodexStatus.claude.v1"
    private static let maximumPayloadSize = 8 * 1024 * 1024
    private static let hooks: [(event: String, matcher: String?)] = [
        ("SessionStart", nil), ("UserPromptSubmit", nil),
        ("PreToolUse", "AskUserQuestion|ExitPlanMode"),
        ("PostToolUse", nil), ("PostToolUseFailure", nil),
        ("PermissionRequest", nil), ("Notification", "permission_prompt"),
        ("Stop", nil), ("StopFailure", nil), ("SessionEnd", nil)
    ]

    let file: URL
    let executable: URL

    init(
        file: URL = Self.settingsFile,
        executable: URL = Bundle.main.executableURL ?? URL(fileURLWithPath: CommandLine.arguments[0])
    ) {
        self.file = file.resolvingSymlinksInPath()
        self.executable = executable
    }

    static var settingsFile: URL {
        if let path = ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true).appending(path: "settings.json")
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".claude/settings.json")
    }

    private var command: String { shellQuote(executable.path) + " --claude-hook" + Self.commandMarker }

    func isConnected() throws -> Bool {
        guard let data = try currentContents() else { return false }
        let settings = try parse(data)
        if settings["disableAllHooks"] as? Bool == true { return false }
        guard let hooks = settings["hooks"] as? [String: Any] else { return false }
        return Self.hooks.allSatisfy { spec in
            let matchers = hooks[spec.event] as? [[String: Any]] ?? []
            return matchers.contains { group in
                (group["matcher"] as? String) == spec.matcher
                    && (group["hooks"] as? [[String: Any]] ?? []).contains { entry in
                        entry["type"] as? String == "command" && entry["command"] as? String == command
                    }
            }
        }
    }

    func setConnected(_ connected: Bool) throws {
        let original = try currentContents()
        var settings = try original.map(parse) ?? [:]
        if connected && settings["disableAllHooks"] as? Bool == true {
            throw StoreError(operation: "Claude Code settings disable all hooks.")
        }
        var hooks: [String: Any] = [:]
        if let existing = settings["hooks"] {
            guard let dictionary = existing as? [String: Any] else {
                throw StoreError(operation: "The hooks section in Claude Code settings has an unsupported format.")
            }
            hooks = dictionary
        }
        var changed = false
        for spec in Self.hooks {
            let existing = hooks[spec.event]
            guard existing == nil || existing is [[String: Any]] else {
                throw StoreError(operation: "The \(spec.event) hook in Claude Code settings has an unsupported format.")
            }
            let groups = existing as? [[String: Any]] ?? []
            var sanitized = groups.compactMap { group -> [String: Any]? in
                guard let entries = group["hooks"] as? [[String: Any]] else { return group }
                let kept = entries.filter { entry in
                    entry["type"] as? String != "command"
                        || (entry["command"] as? String)?.hasSuffix(" --claude-hook" + Self.commandMarker) != true
                }
                guard kept.count != entries.count else { return group }
                changed = true
                guard !kept.isEmpty else { return nil }
                var edited = group
                edited["hooks"] = kept
                return edited
            }
            if connected {
                var group: [String: Any] = [
                    "hooks": [["type": "command", "command": command, "timeout": 3]]
                ]
                group["matcher"] = spec.matcher
                sanitized.append(group)
                changed = true
            }
            hooks[spec.event] = sanitized.isEmpty ? nil : sanitized
        }
        guard changed else { return }
        settings["hooks"] = hooks.isEmpty ? nil : hooks
        let updated = try JSONSerialization.data(withJSONObject: settings, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        try writeSettings(updated + Data([10]), replacing: original)
    }

    private func writeSettings(_ data: Data, replacing original: Data?) throws {
        let manager = FileManager.default
        let parent = file.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let scratch = parent.appending(path: ".tallyglow-\(UUID().uuidString)", directoryHint: .isDirectory)
        try manager.createDirectory(at: scratch, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: scratch) }
        let replacement = scratch.appending(path: "settings.json")
        guard manager.createFile(atPath: replacement.path, contents: data, attributes: [.posixPermissions: 0o600]) else {
            throw StoreError(operation: "Could not write Claude Code settings.")
        }
        guard try currentContents() == original else {
            throw StoreError(operation: "Claude Code settings changed while updating. Try again.")
        }
        if original == nil {
            try manager.moveItem(at: replacement, to: file)
        } else {
            _ = try manager.replaceItemAt(file, withItemAt: replacement)
        }
    }

    private func currentContents() throws -> Data? {
        do {
            return try Data(contentsOf: file)
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
            return nil
        }
    }

    private func parse(_ data: Data) throws -> [String: Any] {
        guard let dictionary = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw StoreError(operation: "Could not read Claude Code settings as JSON.")
        }
        return dictionary
    }

    static func readPayload(from input: FileHandle) throws -> Data? {
        var data = Data()
        while data.count <= maximumPayloadSize {
            let remaining = maximumPayloadSize + 1 - data.count
            guard let next = try input.read(upToCount: min(64 * 1024, remaining)), !next.isEmpty else { return data }
            data.append(next)
        }
        return nil
    }

    static func receive(_ data: Data, store: AgentEvents = AgentEvents(),
                        environment: [String: String] = ProcessInfo.processInfo.environment, now: Date = .now) throws {
        let payload = try JSONDecoder().decode(HookInput.self, from: data)
        let status: Signal
        switch payload.hook_event_name {
        case "SessionStart", "SessionEnd", "StopFailure": status = .idle
        case "UserPromptSubmit", "PostToolUse", "PostToolUseFailure": status = .working
        case "PermissionRequest": status = .questions
        case "PreToolUse" where ["AskUserQuestion", "ExitPlanMode"].contains(payload.tool_name ?? ""): status = .questions
        case "Notification" where payload.notification_type == "permission_prompt": status = .questions
        case "Stop": status = StatusStore.isDirectQuestion(payload.last_assistant_message) ? .questions : .completed
        default: return
        }
        let folder = payload.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
        // Claude Desktop passes its own session ID to hooks; it is what its claude://code links accept.
        let host = environment["CLAUDE_CODE_HOST_SESSION_ID"].flatMap { ClaudeDesktopSessions.isSessionID($0) ? $0 : nil }
        let origin = SessionOrigin(client: environment["CLAUDE_CODE_ENTRYPOINT"], hostSession: host, cwd: payload.cwd)
        try store.report(agent: agentID, session: payload.session_id, signal: status, label: folder,
                         keepCompletion: payload.hook_event_name == "SessionEnd", origin: origin, now: now)
    }
}

private struct HookInput: Decodable {
    let session_id: String
    let hook_event_name: String
    let cwd: String?
    let tool_name: String?
    let notification_type: String?
    let last_assistant_message: String?
}

func shellQuote(_ value: String) -> String {
    "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
}
