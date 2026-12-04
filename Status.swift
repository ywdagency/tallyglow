import Foundation
import SQLite3

enum Signal: String {
    case questions, working, completed, idle
}

struct Chat {
    let id: String
    let title: String
    let activityAt: Date
    let isUnread: Bool?
    /// Where choosing the chat leads, when its agent supports more than the default.
    let destination: URL?
    /// Shown beside the title when choosing the chat does something other than opening it.
    let actionNote: String?

    init(id: String, title: String, activityAt: Date = .distantPast, isUnread: Bool? = nil,
         destination: URL? = nil, actionNote: String? = nil) {
        self.id = id
        self.title = title
        self.activityAt = activityAt
        self.isUnread = isUnread
        self.destination = destination
        self.actionNote = actionNote
    }
}

struct Snapshot {
    static let completionSignalWindow: TimeInterval = 15 * 60
    static let readyWindow: TimeInterval = 24 * 60 * 60

    var questions: [Chat] = []
    var working: [Chat] = []
    var hasUntrackedRecentCompletion = false
    var completed: [Chat] = []

    var unreadReadyCount: Int { completed.lazy.filter { $0.isUnread == true }.count }

    var signal: Signal {
        if !questions.isEmpty { return .questions }
        if !working.isEmpty { return .working }
        return hasUntrackedRecentCompletion || unreadReadyCount > 0 ? .completed : .idle
    }
}

struct StoreError: LocalizedError {
    let operation: String

    var errorDescription: String? { operation }
}

struct StatusStore {
    let home: URL
    let writerIDs: () throws -> Set<String>

    init(home: URL, writerIDs: (() throws -> Set<String>)? = nil) {
        self.home = home
        self.writerIDs = writerIDs ?? { try Self.openWriters(in: home) }
    }

    static var codexHome: URL {
        if let path = ProcessInfo.processInfo.environment["CODEX_HOME"], !path.isEmpty {
            return URL(fileURLWithPath: path, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appending(path: ".codex", directoryHint: .isDirectory)
    }

    func read(now: Date = .now) throws -> Snapshot {
        let writers = try writerIDs()
        let stateURL = home.appending(path: "state_5.sqlite")
        let historyURL = home.appending(path: "thread_history_1.sqlite")
        var database: OpaquePointer?
        defer { sqlite3_close(database) }
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX
        guard sqlite3_open_v2(stateURL.absoluteString + "?mode=ro", &database, flags, nil) == SQLITE_OK,
              let database else {
            throw StoreError(operation: "Could not open local Codex history.")
        }
        sqlite3_busy_timeout(database, 800)
        guard sqlite3_exec(database, "PRAGMA trusted_schema = OFF; PRAGMA query_only = ON;", nil, nil, nil) == SQLITE_OK else {
            throw StoreError(operation: "Could not configure local Codex history for read-only access.")
        }

        var attachment: OpaquePointer?
        defer { sqlite3_finalize(attachment) }
        guard sqlite3_prepare_v2(database, "ATTACH DATABASE ? AS history", -1, &attachment, nil) == SQLITE_OK,
              sqlite3_bind_text(attachment, 1, historyURL.absoluteString + "?mode=ro", -1, sqliteTransient) == SQLITE_OK,
              sqlite3_step(attachment) == SQLITE_DONE else {
            throw StoreError(operation: "Could not open Codex response history.")
        }

        var query: OpaquePointer?
        defer { sqlite3_finalize(query) }
        guard sqlite3_prepare_v2(database, Self.query, -1, &query, nil) == SQLITE_OK,
              sqlite3_bind_double(query, 1, now.timeIntervalSince1970 - Snapshot.completionSignalWindow) == SQLITE_OK,
              sqlite3_bind_int64(query, 2, Int64(now.timeIntervalSince1970 * 1_000)) == SQLITE_OK,
              sqlite3_bind_double(query, 3, now.timeIntervalSince1970 - Snapshot.readyWindow) == SQLITE_OK else {
            throw StoreError(operation: "Could not read statuses from local Codex history.")
        }

        var snapshot = Snapshot()
        var result = sqlite3_step(query)
        while result == SQLITE_ROW {
            defer { result = sqlite3_step(query) }
            guard let id = string(query, 0), let status = string(query, 2) else { continue }
            let title = string(query, 1)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let chatTitle = title.isEmpty ? "Codex chat" : title
            let activity = Date(timeIntervalSince1970: sqlite3_column_double(query, 8))
            let isUnread = sqlite3_column_type(query, 10) == SQLITE_NULL ? nil : sqlite3_column_int(query, 10) != 0
            let structuredQuestion = sqlite3_column_int(query, 3) > 0
            let recentCompletion = sqlite3_column_int(query, 4) != 0
            let awaitingTextReply = sqlite3_column_int(query, 5) != 0 && Self.isDirectQuestion(string(query, 6))
            let isWorking = status == "inProgress" && writers.contains(id)
            let isReady = sqlite3_column_int(query, 7) != 0

            if (structuredQuestion && (isWorking || status == "completed")) || awaitingTextReply {
                snapshot.questions.append(Chat(id: id, title: chatTitle, activityAt: activity, isUnread: isUnread))
            } else if isWorking {
                snapshot.working.append(Chat(id: id, title: chatTitle, activityAt: activity, isUnread: isUnread))
            } else if isReady {
                let finishedAt = Date(timeIntervalSince1970: sqlite3_column_double(query, 9))
                snapshot.completed.append(Chat(id: id, title: chatTitle, activityAt: finishedAt, isUnread: isUnread))
                if recentCompletion && isUnread == nil { snapshot.hasUntrackedRecentCompletion = true }
            }
        }
        guard result == SQLITE_DONE else {
            throw StoreError(operation: "Local Codex statuses are temporarily unavailable.")
        }
        return snapshot
    }

    private static let query = """
        SELECT t.id, COALESCE(NULLIF(t.name, ''), t.title), turn.status,
               COALESCE(json_array_length(reply.item_json, '$.questions'), 0),
               turn.status = 'completed' AND turn.completed_at >= ?1
                   AND turn.final_agent_item_id IS NOT NULL,
               turn.status = 'completed' AND receipts.first_unread_turn IS NOT NULL
                   AND turn.completed_at >= ?1,
               CASE WHEN turn.status = 'completed' AND receipts.first_unread_turn IS NOT NULL
                         AND turn.completed_at >= ?1
                    THEN json_extract(reply.item_json, '$.text') END,
               turn.status = 'completed' AND reply.item_id IS NOT NULL
                   AND turn.completed_at >= ?3,
               t.updated_at_ms / 1000.0, turn.completed_at,
               CASE WHEN receipts.thread_id IS NOT NULL THEN receipts.first_unread_turn IS NOT NULL END
        FROM threads t
        JOIN history.thread_turns turn ON turn.rowid = (
            SELECT latest.rowid FROM history.thread_turns latest
            WHERE latest.thread_id = t.id ORDER BY latest.rollout_ordinal DESC LIMIT 1
        )
        LEFT JOIN history.thread_items reply ON reply.thread_id = t.id
            AND reply.turn_id = turn.turn_id AND reply.item_id = turn.final_agent_item_id
            AND NOT EXISTS (
                SELECT 1 FROM history.thread_items answer
                WHERE answer.thread_id = t.id AND answer.turn_id = turn.turn_id
                    AND answer.item_type = 'userMessage' AND answer.rollout_ordinal > reply.rollout_ordinal
            )
        LEFT JOIN thread_read_receipts receipts ON receipts.thread_id = t.id
        WHERE t.archived = 0 AND t.attached_thread_parent_id IS NULL
            AND t.source = 'vscode' AND t.originator IN ('Codex Desktop', 'codex_work_desktop')
            AND t.updated_at_ms <= ?2
        ORDER BY t.updated_at_ms DESC
        """

    static func isDirectQuestion(_ message: String?) -> Bool {
        guard let message else { return false }
        let ending = message.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "*_"))
        guard ending.hasSuffix("?") else { return false }
        // A question in a quoted passage, code block, or Markdown link should not trigger an alert.
        guard let lastLine = ending.split(separator: "\n").last else { return false }
        let line = lastLine.trimmingCharacters(in: .whitespacesAndNewlines)
        return !line.hasPrefix(">") && !line.hasPrefix("`")
    }

    private static func openWriters(in home: URL) throws -> Set<String> {
        let directory = home.appending(path: "thread-writer-locks", directoryHint: .isDirectory)
        guard FileManager.default.fileExists(atPath: directory.path) else { return [] }
        let command = Process()
        let pipe = Pipe()
        command.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        command.arguments = ["-w", "-a", "-c", "codex", "+d", directory.path, "-Fn"]
        command.standardOutput = pipe
        command.standardError = FileHandle.nullDevice
        try command.run()
        let output = pipe.fileHandleForReading.readDataToEndOfFile()
        command.waitUntilExit()
        guard command.terminationReason == .exit, command.terminationStatus <= 1 else {
            throw StoreError(operation: "Could not check running Codex tasks.")
        }

        return Set(String(decoding: output, as: UTF8.self).split(separator: "\n").compactMap { field in
            guard field.hasPrefix("n"), field.hasSuffix(".lock") else { return nil }
            let name = field.dropFirst().split(separator: "/").last?.dropLast(".lock".count)
            guard let name, UUID(uuidString: String(name)) != nil else { return nil }
            return String(name).lowercased()
        })
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

private func string(_ statement: OpaquePointer?, _ column: Int32) -> String? {
    sqlite3_column_text(statement, column).map { String(cString: $0) }
}
