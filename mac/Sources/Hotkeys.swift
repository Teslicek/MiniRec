import AppKit
import Carbon.HIToolbox

enum Action: Int, CaseIterable {
    case record, clip, replay, show, trim, compress, screenshot

    var label: String {
        switch self {
        case .record: "Start / stop recording"
        case .clip: "Save replay clip"
        case .replay: "Replay buffer on / off"
        case .show: "Show MiniRec"
        case .trim: "Open trimmer"
        case .compress: "Open compressor"
        case .screenshot: "Take screenshot"
        }
    }

    var key: String { "hotkey_\(self)" }
}

struct Hotkey: Equatable {
    let modifiers: Int
    let key: Int

    private static let modifierNames: [(flag: Int, name: String, label: String)] = [(controlKey, "ctrl", "Ctrl"), (optionKey, "alt", "Option"), (shiftKey, "shift", "Shift"), (cmdKey, "cmd", "Cmd")]
    private static let functionKeys = [kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6, kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12, kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20]
    private static let navigationKeys = [kVK_PageUp: "Page Up", kVK_PageDown: "Page Down", kVK_Home: "Home", kVK_End: "End", kVK_Help: "Insert"]
    private static let otherKeys = [kVK_Space: "Space", kVK_Return: "Return", kVK_Tab: "Tab", kVK_Delete: "Backspace", kVK_ForwardDelete: "Delete", kVK_LeftArrow: "Left", kVK_RightArrow: "Right", kVK_UpArrow: "Up", kVK_DownArrow: "Down", kVK_ANSI_KeypadEnter: "Enter"]

    init(modifiers: Int, key: Int) {
        self.modifiers = modifiers
        self.key = key
    }

    init(_ event: NSEvent) {
        let flags: [(NSEvent.ModifierFlags, Int)] = [(.control, controlKey), (.option, optionKey), (.shift, shiftKey), (.command, cmdKey)]

        self.init(modifiers: flags.filter { event.modifierFlags.contains($0.0) }.reduce(0) { $0 | $1.1 }, key: Int(event.keyCode))
    }

    init?(_ text: String) {
        var parts = text.split(separator: "+").map(String.init)

        guard let key = parts.popLast().flatMap(Int.init) else { return nil }

        var modifiers = 0

        for part in parts {
            guard let modifier = Self.modifierNames.first(where: { $0.name == part }) else { return nil }

            modifiers |= modifier.flag
        }

        self.init(modifiers: modifiers, key: key)
    }

    var encoded: String {
        (Self.modifierNames.filter { modifiers & $0.flag != 0 }.map(\.name) + [String(key)]).joined(separator: "+")
    }

    var label: String {
        (Self.modifierNames.filter { modifiers & $0.flag != 0 }.map(\.label) + [keyName]).joined(separator: "+")
    }

    var isSafe: Bool {
        modifiers & (controlKey | optionKey | cmdKey) != 0 || Self.functionKeys.contains(key) || Self.navigationKeys[key] != nil
    }

    private var keyName: String {
        if let index = Self.functionKeys.firstIndex(of: key) {
            return "F\(index + 1)"
        }

        return Self.navigationKeys[key] ?? Self.otherKeys[key] ?? typedCharacter ?? "Key \(key)"
    }

    private var typedCharacter: String? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(), let property = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else { return nil }

        let layout = Unmanaged<CFData>.fromOpaque(property).takeUnretainedValue() as Data
        var characters = [UniChar](repeating: 0, count: 4)
        var length = 0
        var dead: UInt32 = 0
        let status = layout.withUnsafeBytes {
            UCKeyTranslate($0.bindMemory(to: UCKeyboardLayout.self).baseAddress, UInt16(key), UInt16(kUCKeyActionDisplay), 0, UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask), &dead, characters.count, &length, &characters)
        }
        let text = String(utf16CodeUnits: characters, count: length).uppercased()

        return status == noErr && !text.trimmingCharacters(in: .whitespacesAndNewlines.union(.controlCharacters)).isEmpty ? text : nil
    }
}

typealias Bindings = [Action: Hotkey]

let defaultBindings: Bindings = [
    .record: Hotkey(modifiers: controlKey | optionKey, key: kVK_ANSI_R),
    .clip: Hotkey(modifiers: controlKey | optionKey, key: kVK_ANSI_S),
    .screenshot: Hotkey(modifiers: controlKey | optionKey, key: kVK_ANSI_A),
]

@MainActor
final class HotkeyCenter {
    static let shared = HotkeyCenter()

    var fired: ((Action) -> Void)?

    private let signature: OSType = 0x4d52_4543
    private var registered: [EventHotKeyRef] = []

    private init() {
        var pressed = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))

        InstallEventHandler(GetEventDispatcherTarget(), { _, event, _ in
            var id = EventHotKeyID()

            GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID), nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            MainActor.assumeIsolated {
                if let action = Action(rawValue: Int(id.id)) {
                    HotkeyCenter.shared.fired?(action)
                }
            }
            return noErr
        }, 1, &pressed, nil, nil)
    }

    func register(_ bindings: Bindings) -> [String] {
        unregister()

        return Action.allCases.compactMap { action in
            guard let hotkey = bindings[action] else { return nil }
            guard let reference = add(hotkey, action.rawValue) else { return "\(hotkey.label) (\(action.label))" }

            registered.append(reference)
            return nil
        }
    }

    func unregister() {
        registered.forEach { UnregisterEventHotKey($0) }
        registered = []
    }

    func available(_ hotkey: Hotkey) -> Bool {
        guard let reference = add(hotkey, 100) else { return false }

        UnregisterEventHotKey(reference)
        return true
    }

    private func add(_ hotkey: Hotkey, _ id: Int) -> EventHotKeyRef? {
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(UInt32(hotkey.key), UInt32(hotkey.modifiers), EventHotKeyID(signature: signature, id: UInt32(id)), GetEventDispatcherTarget(), 0, &reference)

        return status == noErr ? reference : nil
    }
}
