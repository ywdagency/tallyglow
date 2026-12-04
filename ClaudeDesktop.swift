import Foundation

/// Where a Claude Code session runs, as its hooks report it.
struct SessionOrigin {
    /// CLAUDE_CODE_ENTRYPOINT, e.g. "claude-desktop" or "cli".
    let client: String?
    /// Claude Desktop's own session ID (local_…), when the session runs in the desktop app.
    let hostSession: String?
    let cwd: String?

    var isDesktop: Bool { client == ClaudeDesktopSessions.desktopClient || hostSession != nil }
}

/// Reads the session records Claude Desktop keeps for its Code tab, read-only, to name sessions,
/// tell whether a ready result was looked at, and link to the session itself.
final class ClaudeDesktopSessions {
    static let shared = ClaudeDesktopSessions()
    static let desktopClient = "claude-desktop"
    static let bundleIdentifier = "com.anthropic.claudefordesktop"
    static let resumeScheme = "tallyglow-resume"
    static let resumeNote = "Copy resume command"
    private static let maximumRecordSize = 32 * 1024 * 1024

    struct Record {
        let sessionID: String
        let cliSessionIDs: [String]
        let title: String?
        let isArchived: Bool
        let lastFocusedAt: Date?
    }

    private let root: URL
    private let lock = NSLock()
    private var cache: [String: (modified: Date, record: Record?)] = [:]

    init(root: URL = URL.applicationSupportDirectory.appending(path: "Claude/claude-code-sessions", directoryHint: .isDirectory)) {
        self.root = root
    }

    /// Matches what Claude Desktop accepts in claude://code links: local_ followed by 1–64 of [A-Za-z0-9-].
    static func isSessionID(_ value: String) -> Bool {
        guard value.hasPrefix("local_") else { return false }
        let rest = value.utf8.dropFirst(6)
        return (1...64).contains(rest.count) && rest.allSatisfy { byte in
            (48...57).contains(byte) || (65...90).contains(byte) || (97...122).contains(byte) || byte == 45
        }
    }

    static func destination(forSession sessionID: String) -> URL? {
        guard isSessionID(sessionID) else { return nil }
        var components = URLComponents()
        components.scheme = "claude"
        components.host = "code"
        components.path = "/continue"
        components.queryItems = [URLQueryItem(name: "session", value: sessionID)]
        return components.url
    }

    static func resumeDestination(session: String, cwd: String?) -> URL? {
        var components = URLComponents()
        components.scheme = resumeScheme
        components.host = "copy"
        components.queryItems = [URLQueryItem(name: "session", value: session)] + (cwd.map { [URLQueryItem(name: "cwd", value: $0)] } ?? [])
        return components.url
    }

    /// The shell command that reopens a terminal session, from a resume destination.
    static func resumeCommand(for url: URL) -> String? {
        guard url.scheme == resumeScheme,
              let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems,
              let session = items.first(where: { $0.name == "session" })?.value, !session.isEmpty else { return nil }
        let resume = "claude --resume " + shellQuote(session)
        guard let cwd = items.first(where: { $0.name == "cwd" })?.value, !cwd.isEmpty else { return resume }
        return "cd " + shellQuote(cwd) + " && " + resume
    }

    struct Index {
        let bySession: [String: Record]
        let byCLISession: [String: Record]

        init(_ records: [Record]) {
            bySession = Dictionary(records.map { ($0.sessionID, $0) }, uniquingKeysWith: { first, _ in first })
            var cli: [String: Record] = [:]
            for record in records { for id in record.cliSessionIDs where cli[id] == nil { cli[id] = record } }
            byCLISession = cli
        }

        /// The chat as the menu should show it, or nil when the session is archived or deleted in Claude Desktop.
        func chat(for chat: Chat, status: Signal, origin: SessionOrigin, viewedAt: Date?) -> Chat? {
            ClaudeDesktopSessions.chat(for: chat, record: origin.hostSession.flatMap { bySession[$0] } ?? byCLISession[chat.id],
                                       status: status, origin: origin, viewedAt: viewedAt)
        }
    }

    func index() -> Index { Index(currentRecords()) }

    private static func chat(for chat: Chat, record: Record?, status: Signal, origin: SessionOrigin, viewedAt: Date?) -> Chat? {
        if let record {
            guard !record.isArchived else { return nil }
            let lastSeen = [record.lastFocusedAt, viewedAt].compactMap { $0 }.max()
            return Chat(id: chat.id, title: record.title ?? chat.title, activityAt: chat.activityAt,
                        isUnread: Self.isUnread(status: status, finishedAt: chat.activityAt, lastSeen: lastSeen),
                        destination: Self.destination(forSession: record.sessionID))
        }
        // A desktop session without a record was deleted in the app. Rows recorded before Tallyglow kept the
        // client have no way to tell a deleted desktop session from a terminal one, so they are left out too.
        guard origin.client != nil, !origin.isDesktop else { return nil }
        return Chat(id: chat.id, title: chat.title, activityAt: chat.activityAt,
                    isUnread: Self.isUnread(status: status, finishedAt: chat.activityAt, lastSeen: viewedAt),
                    destination: Self.resumeDestination(session: chat.id, cwd: origin.cwd), actionNote: Self.resumeNote)
    }

    private static func isUnread(status: Signal, finishedAt: Date, lastSeen: Date?) -> Bool? {
        guard status == .completed else { return nil }
        guard let lastSeen else { return true }
        return finishedAt > lastSeen
    }

    func currentRecords() -> [Record] {
        let manager = FileManager.default
        var files: [(URL, Date)] = []
        let keys: [URLResourceKey] = [.contentModificationDateKey, .isRegularFileKey]
        for account in (try? manager.contentsOfDirectory(at: root, includingPropertiesForKeys: nil)) ?? [] {
            for organization in (try? manager.contentsOfDirectory(at: account, includingPropertiesForKeys: nil)) ?? [] {
                let entries = (try? manager.contentsOfDirectory(at: organization, includingPropertiesForKeys: keys)) ?? []
                for file in entries where file.lastPathComponent.hasPrefix("local_") && file.pathExtension == "json" {
                    guard let values = try? file.resourceValues(forKeys: Set(keys)), values.isRegularFile == true,
                          let modified = values.contentModificationDate else { continue }
                    files.append((file, modified))
                }
            }
        }
        lock.lock()
        defer { lock.unlock() }
        var next: [String: (modified: Date, record: Record?)] = [:]
        for (file, modified) in files {
            if let cached = cache[file.path], cached.modified == modified {
                next[file.path] = cached
            } else {
                next[file.path] = (modified, Self.parse(file))
            }
        }
        cache = next
        return next.values.compactMap(\.record)
    }

    private static func parse(_ file: URL) -> Record? {
        guard let data = try? Data(contentsOf: file, options: .mappedIfSafe), data.count <= maximumRecordSize,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let sessionID = object["sessionId"] as? String, isSessionID(sessionID) else { return nil }
        let cliIDs = ["cliSessionId", "lastAssistantCliSessionId", "preClearCliSessionId", "unarchivedCliSessionId"]
            .compactMap { object[$0] as? String }.filter { !$0.isEmpty }
        let title = (object["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let focused = (object["lastFocusedAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue / 1000) }
        return Record(sessionID: sessionID, cliSessionIDs: cliIDs, title: title?.isEmpty == false ? title : nil,
                      isArchived: object["isArchived"] as? Bool == true, lastFocusedAt: focused)
    }
}
