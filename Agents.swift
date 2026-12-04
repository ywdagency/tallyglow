import Foundation
import SQLite3

struct CustomAgent: Identifiable, Codable {
    let id: UUID
    let name: String
    var enabled: Bool

    var key: String { id.uuidString.lowercased() }
}

struct AgentSettings: Codable {
    static let chatLimitRange = 1...50
    static let defaultChatLimit = 10

    var codexEnabled = true
    var custom: [CustomAgent] = []
    var mixedProgress: MixedProgressStyle?
    var chatLimit: Int?
    var notifyOnQuestions: Bool?
    var notifyOnReady: Bool?
    var enableUnreadShortcut: Bool?
    var customUnreadShortcut: ShortcutCombination?
    var chatShortcuts: [String: ShortcutPreference]?

    var mixedProgressStyle: MixedProgressStyle { mixedProgress ?? .orbit }
    var questionsAlertsEnabled: Bool { notifyOnQuestions ?? true }
    var readyAlertsEnabled: Bool { notifyOnReady ?? false }

    func shortcut(for action: ShortcutAction) -> ShortcutPreference {
        if let preference = chatShortcuts?[action.rawValue] { return preference }
        if action == .firstUnreadResult {
            return ShortcutPreference(customCombination: customUnreadShortcut, enabled: enableUnreadShortcut ?? true)
        }
        return ShortcutPreference()
    }

    mutating func setShortcut(_ preference: ShortcutPreference, for action: ShortcutAction) {
        if chatShortcuts == nil { chatShortcuts = [:] }
        chatShortcuts?[action.rawValue] = preference
    }
    var maximumChats: Int {
        min(Self.chatLimitRange.upperBound, max(Self.chatLimitRange.lowerBound, chatLimit ?? Self.defaultChatLimit))
    }

    static var directory: URL {
        let environment = ProcessInfo.processInfo.environment
        if let path = [environment["TALLYGLOW_HOME"], environment["CODEX_STATUS_HOME"]].compactMap({ $0 }).first(where: { !$0.isEmpty }) {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        let support = URL.applicationSupportDirectory
        let current = support.appending(path: "Tallyglow", directoryHint: .isDirectory)
        let legacy = support.appending(path: "Codex Status", directoryHint: .isDirectory)
        if FileManager.default.fileExists(atPath: current.path) { return current }
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : current
    }

    static func load(from directory: URL = directory) throws -> AgentSettings {
        let file = directory.appending(path: "agents.json")
        guard FileManager.default.fileExists(atPath: file.path) else { return AgentSettings() }
        return try JSONDecoder().decode(AgentSettings.self, from: Data(contentsOf: file))
    }

    func save(to directory: URL = Self.directory) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(self).write(to: directory.appending(path: "agents.json"), options: .atomic)
    }
}

struct AgentStatus {
    let id: String
    let name: String
    let snapshot: Snapshot?
}

struct Dashboard {
    let agents: [AgentStatus]

    var menuBarDashboards: (primary: Dashboard, claude: Dashboard?) {
        let primary = Dashboard(agents: agents.filter { $0.id != ClaudeHooks.agentID })
        let claude = agents.first { $0.id == ClaudeHooks.agentID }.map { Dashboard(agents: [$0]) }
        return (primary, claude)
    }

    var unreadReadyCount: Int {
        agents.reduce(0) { $0 + ($1.snapshot?.unreadReadyCount ?? 0) }
    }

    var reviewSummary: String? {
        switch unreadReadyCount {
        case 0: nil
        case 1: "1 result to review"
        case let count: "\(count) results to review"
        }
    }

    var signal: Signal? {
        let signals = agents.compactMap { $0.snapshot?.signal }
        if signals.contains(.questions) { return .questions }
        if signals.contains(.working) { return .working }
        if unreadReadyCount > 0 { return .completed }
        if signals.count != agents.count { return nil }
        return signals.contains(.completed) ? .completed : .idle
    }

    var hasMixedProgress: Bool {
        signal == .working && unreadReadyCount > 0
    }

    func count(_ signal: Signal) -> Int {
        agents.reduce(0) { count, agent in
            switch signal {
            case .questions: count + (agent.snapshot?.questions.count ?? 0)
            case .working: count + (agent.snapshot?.working.count ?? 0)
            case .completed, .idle: count + (agent.snapshot?.signal == signal ? 1 : 0)
            }
        }
    }

    static func read(settings: AgentSettings, claudeConnected: Bool) -> Dashboard {
        let custom = settings.custom.filter(\.enabled)
        let events = try? AgentEvents().read(claudeSessions: claudeConnected ? ClaudeDesktopSessions.shared : nil)
        var agents: [AgentStatus] = []
        if settings.codexEnabled {
            let codex = try? StatusStore(home: StatusStore.codexHome).read()
            agents.append(AgentStatus(id: "codex", name: "Codex", snapshot: codex))
        }
        if claudeConnected {
            agents.append(AgentStatus(id: ClaudeHooks.agentID, name: "Claude", snapshot: events.map { $0[ClaudeHooks.agentID] ?? Snapshot() }))
        }
        agents += custom.map { agent in
            AgentStatus(id: agent.key, name: agent.name, snapshot: events.map { $0[agent.key] ?? Snapshot() })
        }
        return Dashboard(agents: agents)
    }
}

struct AgentEvents {
    var directory: URL = AgentSettings.directory

    private var file: URL { directory.appending(path: "events.sqlite3") }

    func report(
        agent: String,
        session: String,
        signal: Signal,
        label: String?,
        keepCompletion: Bool = false,
        origin: SessionOrigin? = nil,
        now: Date = .now
    ) throws {
        guard !session.isEmpty, session.utf8.count <= 256, !session.contains("\0") else {
            throw StoreError(operation: "Enter a session ID of up to 256 bytes.")
        }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let db = try EventDatabase(file: file, mode: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS events (
                agent TEXT NOT NULL, session TEXT NOT NULL, status TEXT NOT NULL,
                label TEXT, updated_at REAL NOT NULL, PRIMARY KEY (agent, session)
            )
            """)
        try Self.migrate(db)
        let query = """
            INSERT INTO events (agent, session, status, label, updated_at, client, host_session, cwd)
            VALUES (?1, ?2, ?3, ?4, ?5, ?7, ?8, ?9)
            ON CONFLICT (agent, session) DO UPDATE SET
                status = excluded.status, label = COALESCE(excluded.label, events.label),
                updated_at = excluded.updated_at,
                client = COALESCE(excluded.client, events.client),
                host_session = COALESCE(excluded.host_session, events.host_session),
                cwd = COALESCE(excluded.cwd, events.cwd)
            WHERE excluded.updated_at >= events.updated_at
                AND (?6 = 0 OR events.status != 'completed')
            """
        let statement = try db.prepare(query)
        defer { sqlite3_finalize(statement) }
        db.bind(agent, to: 1, in: statement)
        db.bind(session, to: 2, in: statement)
        db.bind(signal.rawValue, to: 3, in: statement)
        if let label {
            let cleaned = label.split(whereSeparator: { $0.isNewline || $0.isWhitespace }).joined(separator: " ")
            if !cleaned.isEmpty { db.bind(String(cleaned.prefix(100)), to: 4, in: statement) }
        }
        sqlite3_bind_double(statement, 5, now.timeIntervalSince1970)
        sqlite3_bind_int(statement, 6, keepCompletion ? 1 : 0)
        for (index, value) in [(Int32(7), origin?.client), (8, origin?.hostSession), (9, origin?.cwd)] {
            if let value, !value.isEmpty, value.utf8.count <= 4096, !value.contains("\0") { db.bind(value, to: index, in: statement) }
        }
        guard sqlite3_step(statement) == SQLITE_DONE else { throw db.error }
    }

    /// Records that the person opened a session from Tallyglow, so its ready result no longer counts as unread.
    func markViewed(agent: String, session: String, now: Date = .now) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let db = try EventDatabase(file: file, mode: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        try db.execute("""
            CREATE TABLE IF NOT EXISTS views (
                agent TEXT NOT NULL, session TEXT NOT NULL, viewed_at REAL NOT NULL, PRIMARY KEY (agent, session)
            )
            """)
        let statement = try db.prepare("""
            INSERT INTO views (agent, session, viewed_at) VALUES (?1, ?2, ?3)
            ON CONFLICT (agent, session) DO UPDATE SET viewed_at = MAX(views.viewed_at, excluded.viewed_at)
            """)
        defer { sqlite3_finalize(statement) }
        db.bind(agent, to: 1, in: statement)
        db.bind(session, to: 2, in: statement)
        sqlite3_bind_double(statement, 3, now.timeIntervalSince1970)
        guard sqlite3_step(statement) == SQLITE_DONE else { throw db.error }
    }

    private static func migrate(_ db: EventDatabase) throws {
        let requiredColumns = ["client", "host_session", "cwd"]
        let existing = try db.columns(of: "events")
        guard !requiredColumns.allSatisfy(existing.contains) else { return }
        try db.writeTransaction {
            let current = try db.columns(of: "events")
            for column in requiredColumns where !current.contains(column) {
                try db.execute("ALTER TABLE events ADD COLUMN \(column) TEXT")
            }
        }
    }

    func read(now: Date = .now, claudeSessions: ClaudeDesktopSessions? = nil) throws -> [String: Snapshot] {
        guard FileManager.default.fileExists(atPath: file.path) else { return [:] }
        let db = try EventDatabase(file: file, mode: SQLITE_OPEN_READONLY)
        let claudeIndex = claudeSessions?.index()
        let columns = try db.columns(of: "events")
        let extra = ["client", "host_session", "cwd"].map { columns.contains($0) ? $0 : "NULL" }.joined(separator: ", ")
        let viewed = try db.columns(of: "views").contains("viewed_at")
            ? "(SELECT viewed_at FROM views WHERE views.agent = events.agent AND views.session = events.session)"
            : "NULL"
        let statement = try db.prepare("""
            SELECT agent, session, status, label, updated_at, \(extra), \(viewed) FROM events
            WHERE status IN ('completed', 'working', 'questions') AND updated_at >= ?1
            ORDER BY updated_at DESC
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, now.timeIntervalSince1970 - Snapshot.readyWindow)
        let recentCutoff = now.addingTimeInterval(-Snapshot.completionSignalWindow)
        var snapshots: [String: Snapshot] = [:]
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            defer { result = sqlite3_step(statement) }
            guard let agent = db.value(0, in: statement), let session = db.value(1, in: statement),
                  let status = db.value(2, in: statement).flatMap(Signal.init(rawValue:)) else { continue }
            let activity = Date(timeIntervalSince1970: sqlite3_column_double(statement, 4))
            var chat = Chat(id: session, title: db.value(3, in: statement) ?? "Session \(session.prefix(8))", activityAt: activity)
            if agent == ClaudeHooks.agentID, let claudeIndex {
                let origin = SessionOrigin(client: db.value(5, in: statement), hostSession: db.value(6, in: statement),
                                           cwd: db.value(7, in: statement))
                let viewedAt = sqlite3_column_type(statement, 8) == SQLITE_NULL
                    ? nil : Date(timeIntervalSince1970: sqlite3_column_double(statement, 8))
                guard let resolved = claudeIndex.chat(for: chat, status: status, origin: origin, viewedAt: viewedAt) else { continue }
                chat = resolved
            }
            switch status {
            case .working: snapshots[agent, default: Snapshot()].working.append(chat)
            case .questions: snapshots[agent, default: Snapshot()].questions.append(chat)
            case .completed:
                if activity >= recentCutoff { snapshots[agent, default: Snapshot()].hasUntrackedRecentCompletion = true }
                snapshots[agent, default: Snapshot()].completed.append(chat)
            case .idle: break
            }
        }
        guard result == SQLITE_DONE else { throw db.error }
        return snapshots
    }

    func clear(agent: String) throws {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        let db = try EventDatabase(file: file, mode: SQLITE_OPEN_READWRITE)
        try db.writeTransaction {
            for table in ["events", "views"] where try !db.columns(of: table).isEmpty {
                let statement = try db.prepare("DELETE FROM \(table) WHERE agent = ?1")
                defer { sqlite3_finalize(statement) }
                db.bind(agent, to: 1, in: statement)
                guard sqlite3_step(statement) == SQLITE_DONE else { throw db.error }
            }
        }
    }
}

private final class EventDatabase {
    private var handle: OpaquePointer?
    var error: StoreError { StoreError(operation: "Could not read or update local agent statuses.") }

    init(file: URL, mode: Int32) throws {
        let result = sqlite3_open_v2(file.path, &handle, mode | SQLITE_OPEN_NOMUTEX, nil)
        if result != SQLITE_OK || sqlite3_exec(handle, "PRAGMA trusted_schema = OFF;", nil, nil, nil) != SQLITE_OK {
            sqlite3_close(handle)
            handle = nil
            throw error
        }
        sqlite3_busy_timeout(handle, 800)
    }

    deinit { sqlite3_close(handle) }

    func execute(_ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw error }
    }

    func writeTransaction(_ update: () throws -> Void) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try update()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func prepare(_ sql: String) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else { throw error }
        return statement
    }

    func bind(_ value: String, to index: Int32, in statement: OpaquePointer) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, index, value, -1, transient)
    }

    func columns(of table: String) throws -> Set<String> {
        let statement = try prepare("SELECT name FROM pragma_table_info(?1)")
        defer { sqlite3_finalize(statement) }
        bind(table, to: 1, in: statement)
        var names: Set<String> = []
        var result = sqlite3_step(statement)
        while result == SQLITE_ROW {
            if let name = value(0, in: statement) { names.insert(name) }
            result = sqlite3_step(statement)
        }
        guard result == SQLITE_DONE else { throw error }
        return names
    }

    func value(_ index: Int32, in statement: OpaquePointer) -> String? {
        sqlite3_column_text(statement, index).map { String(cString: $0) }
    }
}
