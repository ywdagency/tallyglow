import Foundation
import os
import UserNotifications

enum NotificationPermission {
    case checking, needsPermission, allowed, denied
}

struct AgentAlert {
    let row: ChatRow
    let signal: Signal
}

struct AlertTransitions {
    private struct Seen {
        let questions: Set<String>
        let completed: [String: Date]

        init(_ snapshot: Snapshot) {
            questions = Set(snapshot.questions.map(\.id))
            completed = Dictionary(snapshot.completed.map { ($0.id, $0.activityAt) }, uniquingKeysWith: max)
        }
    }

    private var seen: [String: Seen] = [:]

    mutating func update(_ dashboard: Dashboard) -> [AgentAlert] {
        let connected = Set(dashboard.agents.map(\.id))
        seen = seen.filter { connected.contains($0.key) }
        return dashboard.agents.flatMap { agent -> [AgentAlert] in
            // Keep the last good observation during temporary read failures.
            guard let snapshot = agent.snapshot else { return [] }
            let previous = seen.updateValue(Seen(snapshot), forKey: agent.id)
            // Start from the current state without alerting for an existing backlog.
            guard let previous else { return [] }
            let questions = snapshot.questions.filter { !previous.questions.contains($0.id) }
            let ready = snapshot.completed.filter { chat in
                chat.isUnread != false && chat.activityAt > (previous.completed[chat.id] ?? .distantPast)
            }
            return questions.map { alert(for: $0, signal: .questions, agent: agent) }
                + ready.map { alert(for: $0, signal: .completed, agent: agent) }
        }
    }

    private func alert(for chat: Chat, signal: Signal, agent: AgentStatus) -> AgentAlert {
        AgentAlert(row: ChatRow(agentID: agent.id, agentName: agent.name, chat: chat), signal: signal)
    }
}

final class AgentNotifications: NSObject, UNUserNotificationCenterDelegate {
    private let center = UNUserNotificationCenter.current()
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Tallyglow", category: "Notifications")
    private var transitions = AlertTransitions()
    private var permission = NotificationPermission.checking

    var permissionChanged: ((NotificationPermission) -> Void)?
    var permissionRequestFailed: (() -> Void)?
    var openChat: ((URL?, String) -> Void)?

    func start() {
        center.delegate = self
        refreshPermission()
    }

    func refreshPermission() {
        center.getNotificationSettings { [weak self] settings in
            let permission: NotificationPermission
            switch settings.authorizationStatus {
            case .notDetermined: permission = .needsPermission
            case .authorized, .provisional: permission = .allowed
            default: permission = .denied
            }
            DispatchQueue.main.async {
                self?.permission = permission
                self?.permissionChanged?(permission)
            }
        }
    }

    func requestPermission() {
        center.requestAuthorization(options: [.alert, .sound]) { [weak self] _, error in
            if let error {
                self?.logger.error("Notification authorization failed: \(error.localizedDescription, privacy: .private)")
                DispatchQueue.main.async { self?.permissionRequestFailed?() }
            }
            self?.refreshPermission()
        }
    }

    func update(_ dashboard: Dashboard, settings: AgentSettings) {
        let alerts = transitions.update(dashboard)
        guard permission == .allowed else { return }
        for alert in alerts where alert.signal == .questions ? settings.questionsAlertsEnabled : settings.readyAlertsEnabled {
            let content = UNMutableNotificationContent()
            content.title = alert.signal == .questions ? "Needs Input" : "Ready"
            content.body = alert.row.title
            content.threadIdentifier = alert.row.agentID
            content.sound = .default
            if let destination = alert.row.destination {
                content.userInfo = ["destination": destination.absoluteString]
            }
            let id = "\(alert.signal.rawValue)/\(alert.row.id)"
            center.add(UNNotificationRequest(identifier: id, content: content, trigger: nil)) { [weak self] error in
                if let error {
                    self?.logger.error("Notification delivery failed: \(error.localizedDescription, privacy: .private)")
                }
            }
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .list, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        if response.actionIdentifier == UNNotificationDefaultActionIdentifier {
            let content = response.notification.request.content
            let chatID = content.userInfo["codexChatID"] as? String
            let destination = (content.userInfo["destination"] as? String).flatMap(URL.init(string:))
                ?? chatID.flatMap(ChatRow.codexDestination(chatID:))
            let agentID = content.threadIdentifier
            DispatchQueue.main.async { [weak self] in self?.openChat?(destination, agentID) }
        }
        completionHandler()
    }
}
