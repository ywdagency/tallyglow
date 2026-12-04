import AppKit
import Carbon

enum ShortcutAction: String, CaseIterable, Identifiable {
    case firstUnreadResult, previousChat, nextChat

    var id: Self { self }
    var title: String {
        switch self {
        case .firstUnreadResult: "Open First Unread Result"
        case .previousChat: "Previous Chat"
        case .nextChat: "Next Chat"
        }
    }
    var standard: ShortcutCombination {
        switch self {
        case .firstUnreadResult:
            ShortcutCombination(keyCode: UInt32(kVK_ANSI_R), modifiers: UInt32(controlKey | shiftKey | cmdKey), keyName: "R")
        case .previousChat: ShortcutCombination(keyCode: UInt32(kVK_F16), modifiers: 0, keyName: "F16")
        case .nextChat: ShortcutCombination(keyCode: UInt32(kVK_F17), modifiers: 0, keyName: "F17")
        }
    }
    var eventID: UInt32 {
        switch self {
        case .firstUnreadResult: 1
        case .previousChat: 2
        case .nextChat: 3
        }
    }
}

struct ShortcutPreference: Codable {
    var customCombination: ShortcutCombination?
    var enabled = true
}

struct ShortcutCombination: Codable, Equatable {
    let keyCode: UInt32
    let modifiers: UInt32
    let keyName: String

    private static let functionKeys = [
        kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10,
        kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
    ]
    private static let modifierKeys: [(NSEvent.ModifierFlags, Int, String)] = [
        (.control, controlKey, "⌃"), (.option, optionKey, "⌥"), (.shift, shiftKey, "⇧"), (.command, cmdKey, "⌘")
    ]
    private static let specialKeyNames: [Int: String] = [
        kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌤", kVK_Tab: "⇥", kVK_Space: "Space",
        kVK_Delete: "⌫", kVK_ForwardDelete: "⌦", kVK_Escape: "Esc",
        kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑", kVK_DownArrow: "↓",
        kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟"
    ]

    var label: String {
        Self.modifierKeys.filter { modifiers & UInt32($0.1) != 0 }.map(\.2).joined() + keyName
    }

    static func cancelsRecording(_ event: NSEvent) -> Bool {
        Int(event.keyCode) == kVK_Escape &&
            event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty
    }

    static func capture(_ event: NSEvent) -> Self? {
        let functionKey = functionKeys.firstIndex(of: Int(event.keyCode))
        let hasModifier = !event.modifierFlags.intersection([.command, .option, .control]).isEmpty
        guard functionKey != nil || hasModifier else { return nil }
        let flags = modifierKeys.reduce(0 as UInt32) { flags, modifier in
            event.modifierFlags.contains(modifier.0) ? flags | UInt32(modifier.1) : flags
        }
        let name: String
        if let functionKey {
            name = "F\(functionKey + 1)"
        } else if let special = specialKeyNames[Int(event.keyCode)] {
            name = special
        } else if let first = event.charactersIgnoringModifiers?.first, !first.isWhitespace,
                  let scalar = first.unicodeScalars.first, !CharacterSet.controlCharacters.contains(scalar),
                  !(0xE000...0xF8FF).contains(scalar.value) {
            name = String(first).uppercased()
        } else {
            return nil
        }
        return Self(keyCode: UInt32(event.keyCode), modifiers: flags, keyName: name)
    }
}

final class ChatShortcuts {
    private static let signature: OSType = 0x544C4757
    private struct Registration {
        let combination: ShortcutCombination
        let hotKey: EventHotKeyRef
    }
    private var eventHandler: EventHandlerRef?
    private var registrations: [ShortcutAction: Registration] = [:]
    var onPress: ((ShortcutAction) -> Void)?

    deinit {
        for registration in registrations.values { UnregisterEventHotKey(registration.hotKey) }
        if let eventHandler { RemoveEventHandler(eventHandler) }
    }

    func setCombination(_ combination: ShortcutCombination?, for action: ShortcutAction) -> Bool {
        guard combination != registrations[action]?.combination else { return true }
        let previous = registrations.removeValue(forKey: action)
        if let previous { UnregisterEventHotKey(previous.hotKey) }
        guard let combination else { return true }
        if eventHandler == nil {
            var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            let result = InstallEventHandler(GetApplicationEventTarget(), { _, event, data in
                guard let event, let data else { return OSStatus(eventNotHandledErr) }
                var received = EventHotKeyID()
                let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                               nil, MemoryLayout<EventHotKeyID>.size, nil, &received)
                guard status == noErr, received.signature == ChatShortcuts.signature,
                      let action = ShortcutAction.allCases.first(where: { $0.eventID == received.id }) else {
                    return OSStatus(eventNotHandledErr)
                }
                let shortcuts = Unmanaged<ChatShortcuts>.fromOpaque(data).takeUnretainedValue()
                if shortcuts.registrations[action] != nil { shortcuts.onPress?(action) }
                return noErr
            }, 1, &eventType, Unmanaged.passUnretained(self).toOpaque(), &eventHandler)
            guard result == noErr else { return false }
        }
        if register(combination, for: action) { return true }
        if let previous { _ = register(previous.combination, for: action) }
        return false
    }

    private func register(_ combination: ShortcutCombination, for action: ShortcutAction) -> Bool {
        var hotKey: EventHotKeyRef?
        let identifier = EventHotKeyID(signature: Self.signature, id: action.eventID)
        let status = RegisterEventHotKey(combination.keyCode, combination.modifiers, identifier,
                                         GetApplicationEventTarget(), UInt32(kEventHotKeyExclusive), &hotKey)
        guard status == noErr, let hotKey else { return false }
        registrations[action] = Registration(combination: combination, hotKey: hotKey)
        return true
    }
}
