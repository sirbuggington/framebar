import AppKit
import Carbon
import Combine

struct FramebarKeyBinding: Equatable, Hashable {
    let key: UInt32
    let modifiers: UInt32

    var label: String {
        let symbols = FramebarKeyBinding.modifierChoices.first { $0.mask == modifiers }?.symbols ?? ""
        let name = FramebarKeyBinding.keyChoices.first { $0.code == key }?.name ?? "?"
        return symbols + name
    }

    struct KeyChoice {
        let code: UInt32
        let fallback: String

        var name: String {
            // Function keys have no printable character. For letters and digits, use
            // the user's keyboard layout so the menu matches the physical shortcut.
            guard fallback.count == 1,
                  let input = TISCopyCurrentKeyboardLayoutInputSource()?.takeRetainedValue(),
                  let pointer = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData)
            else { return fallback }
            let data = Unmanaged<CFData>.fromOpaque(pointer).takeUnretainedValue()
            guard let bytes = CFDataGetBytePtr(data) else { return fallback }
            let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
            var deadKey: UInt32 = 0
            var length = 0
            var characters = [UniChar](repeating: 0, count: 8)
            let status = UCKeyTranslate(layout, UInt16(code), UInt16(kUCKeyActionDisplay), 0,
                                        UInt32(LMGetKbdType()), OptionBits(kUCKeyTranslateNoDeadKeysMask),
                                        &deadKey, characters.count, &length, &characters)
            guard status == noErr, length > 0 else { return fallback }
            return String(utf16CodeUnits: characters, count: length).uppercased()
        }
    }

    struct ModifierChoice {
        let mask: UInt32
        let symbols: String
        let name: String
    }

    // These are physical key locations, as required by RegisterEventHotKey.
    static let keyChoices: [KeyChoice] = {
        let entries: [(Int, String)] = [
            (kVK_ANSI_0, "0"), (kVK_ANSI_1, "1"), (kVK_ANSI_2, "2"),
            (kVK_ANSI_3, "3"), (kVK_ANSI_4, "4"), (kVK_ANSI_5, "5"),
            (kVK_ANSI_6, "6"), (kVK_ANSI_7, "7"), (kVK_ANSI_8, "8"), (kVK_ANSI_9, "9"),
            (kVK_ANSI_A, "A"), (kVK_ANSI_B, "B"), (kVK_ANSI_C, "C"), (kVK_ANSI_D, "D"),
            (kVK_ANSI_E, "E"), (kVK_ANSI_F, "F"), (kVK_ANSI_G, "G"), (kVK_ANSI_H, "H"),
            (kVK_ANSI_I, "I"), (kVK_ANSI_J, "J"), (kVK_ANSI_K, "K"), (kVK_ANSI_L, "L"),
            (kVK_ANSI_M, "M"), (kVK_ANSI_N, "N"), (kVK_ANSI_O, "O"), (kVK_ANSI_P, "P"),
            (kVK_ANSI_Q, "Q"), (kVK_ANSI_R, "R"), (kVK_ANSI_S, "S"), (kVK_ANSI_T, "T"),
            (kVK_ANSI_U, "U"), (kVK_ANSI_V, "V"), (kVK_ANSI_W, "W"), (kVK_ANSI_X, "X"),
            (kVK_ANSI_Y, "Y"), (kVK_ANSI_Z, "Z"),
            (kVK_F1, "F1"), (kVK_F2, "F2"), (kVK_F3, "F3"), (kVK_F4, "F4"),
            (kVK_F5, "F5"), (kVK_F6, "F6"), (kVK_F7, "F7"), (kVK_F8, "F8"),
            (kVK_F9, "F9"), (kVK_F10, "F10"), (kVK_F11, "F11"), (kVK_F12, "F12"),
            (kVK_F13, "F13"), (kVK_F14, "F14"), (kVK_F15, "F15"), (kVK_F16, "F16"),
            (kVK_F17, "F17"), (kVK_F18, "F18"), (kVK_F19, "F19"), (kVK_F20, "F20"),
            (kVK_Space, "Space")
        ]
        return entries.map { KeyChoice(code: UInt32($0.0), fallback: $0.1) }
    }()

    static let functionKeyCodes: Set<UInt32> = [
        UInt32(kVK_F1), UInt32(kVK_F2), UInt32(kVK_F3), UInt32(kVK_F4),
        UInt32(kVK_F5), UInt32(kVK_F6), UInt32(kVK_F7), UInt32(kVK_F8),
        UInt32(kVK_F9), UInt32(kVK_F10), UInt32(kVK_F11), UInt32(kVK_F12),
        UInt32(kVK_F13), UInt32(kVK_F14), UInt32(kVK_F15), UInt32(kVK_F16),
        UInt32(kVK_F17), UInt32(kVK_F18), UInt32(kVK_F19), UInt32(kVK_F20)
    ]

    var isValid: Bool {
        guard Self.keyChoices.contains(where: { $0.code == key }),
              Self.modifierChoices.contains(where: { $0.mask == modifiers }) else { return false }
        return modifiers != 0 || Self.functionKeyCodes.contains(key)
    }

    static let modifierChoices: [ModifierChoice] = [
        .init(mask: 0, symbols: "", name: "None (F1–F20)"),
        .init(mask: UInt32(optionKey), symbols: "⌥", name: "Option"),
        .init(mask: UInt32(controlKey), symbols: "⌃", name: "Control"),
        .init(mask: UInt32(controlKey | shiftKey), symbols: "⌃⇧", name: "Control + Shift"),
        .init(mask: UInt32(optionKey | shiftKey), symbols: "⌥⇧", name: "Option + Shift"),
        .init(mask: UInt32(cmdKey | shiftKey), symbols: "⇧⌘", name: "Shift + Command"),
        .init(mask: UInt32(controlKey | optionKey), symbols: "⌃⌥", name: "Control + Option"),
        .init(mask: UInt32(controlKey | cmdKey), symbols: "⌃⌘", name: "Control + Command"),
        .init(mask: UInt32(optionKey | cmdKey), symbols: "⌥⌘", name: "Option + Command"),
        .init(mask: UInt32(controlKey | optionKey | shiftKey), symbols: "⌃⌥⇧", name: "Control + Option + Shift"),
        .init(mask: UInt32(controlKey | optionKey | cmdKey), symbols: "⌃⌥⌘", name: "Control + Option + Command"),
        .init(mask: UInt32(optionKey | shiftKey | cmdKey), symbols: "⌥⇧⌘", name: "Option + Shift + Command")
    ]
}

struct FramebarShortcutAction: Identifiable {
    let id: String
    let title: String
    let original: FramebarKeyBinding
    private let enabledByDefault: Bool

    private init(_ id: String, _ title: String, _ key: Int, _ modifiers: Int = optionKey | shiftKey,
                 enabledByDefault: Bool = true) {
        self.id = id
        self.title = title
        self.enabledByDefault = enabledByDefault
        original = FramebarKeyBinding(key: UInt32(key), modifiers: UInt32(modifiers))
    }

    static let all: [Self] = [
        .init("bar", "All-in-One Capture", kVK_ANSI_2, controlKey | shiftKey),
        .init("area", "Capture area", kVK_ANSI_4),
        .init("window", "Capture window", kVK_ANSI_5),
        .init("screen", "Capture screen", kVK_ANSI_3),
        .init("ocrArea", "Copy text from area", kVK_ANSI_6),
        .init("record", "Record screen", kVK_ANSI_7),
        .init("history", "Open history", kVK_ANSI_8),
        .init("restore", "Restore last preview", kVK_ANSI_9),
        .init("scroll", "Scrolling capture", kVK_ANSI_S, enabledByDefault: false),
        .init("lastArea", "Capture last area", kVK_ANSI_L, enabledByDefault: false)
    ]

    private var defaultsKey: String { "hotkey." + id }

    var binding: FramebarKeyBinding? {
        guard let value = UserDefaults.standard.string(forKey: defaultsKey) else {
            return enabledByDefault ? original : nil
        }
        if value == "off" { return nil }
        let parts = value.split(separator: "/")
        guard parts.count == 2, let key = UInt32(parts[0]), let mods = UInt32(parts[1]) else { return nil }
        let candidate = FramebarKeyBinding(key: key, modifiers: mods)
        return candidate.isValid ? candidate : nil
    }

    func save(_ binding: FramebarKeyBinding?) {
        if let binding {
            UserDefaults.standard.set("\(binding.key)/\(binding.modifiers)", forKey: defaultsKey)
        } else {
            UserDefaults.standard.set("off", forKey: defaultsKey)
        }
    }
}

@MainActor
final class FramebarShortcutStatus: ObservableObject {
    static let shared = FramebarShortcutStatus()
    @Published fileprivate(set) var errors: [String: String] = [:]
}

private let framebarShortcutSignature: OSType = 0x46724272 // FrBr

private let framebarKeyHandler: EventHandlerUPP = { _, event, context in
    guard let event, let context else { return OSStatus(eventNotHandledErr) }
    var identifier = EventHotKeyID()
    let result = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                   nil, MemoryLayout<EventHotKeyID>.size, nil, &identifier)
    guard result == noErr, identifier.signature == framebarShortcutSignature else {
        return OSStatus(eventNotHandledErr)
    }
    let controller = Unmanaged<HotKeyController>.fromOpaque(context).takeUnretainedValue()
    let id = Int(identifier.id)
    MainActor.assumeIsolated {
        controller.perform(id)
    }
    return noErr
}

@MainActor
final class HotKeyController {
    private let action: (String) -> Void
    private var handler: EventHandlerRef?
    private var registrations: [EventHotKeyRef] = []
    private var registeredBindings: [String: FramebarKeyBinding]?
    private(set) var conflicts: [String] = []

    init(action: @escaping (String) -> Void) {
        self.action = action
        reload()
    }

    static func shortcutLabel(for action: String) -> String? {
        FramebarShortcutAction.all.first { $0.id == action }?.binding?.label
    }

    fileprivate func perform(_ index: Int) {
        guard FramebarShortcutAction.all.indices.contains(index) else { return }
        action(FramebarShortcutAction.all[index].id)
    }

    func reload() {
        var configured: [String: FramebarKeyBinding] = [:]
        for item in FramebarShortcutAction.all { configured[item.id] = item.binding }
        guard registeredBindings != configured || !conflicts.isEmpty else { return }
        registeredBindings = configured
        if handler == nil {
            var type = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
            InstallEventHandler(GetApplicationEventTarget(), framebarKeyHandler, 1, &type,
                                Unmanaged.passUnretained(self).toOpaque(), &handler)
        }
        registrations.forEach { UnregisterEventHotKey($0) }
        registrations.removeAll()
        var owners: [FramebarKeyBinding: String] = [:]
        var issues: [String: String] = [:]
        for (index, item) in FramebarShortcutAction.all.enumerated() {
            guard let binding = configured[item.id] else { continue }
            if let existing = owners[binding] {
                issues[item.id] = "Also assigned to " + existing + "."
                continue
            }
            guard handler != nil else {
                issues[item.id] = "Couldn’t start the keyboard shortcut handler."
                continue
            }
            let id = EventHotKeyID(signature: framebarShortcutSignature, id: UInt32(index))
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(binding.key, binding.modifiers, id, GetApplicationEventTarget(),
                                             UInt32(kEventHotKeyExclusive), &reference)
            if status == noErr, let reference {
                registrations.append(reference)
                owners[binding] = item.title
            } else if status == OSStatus(eventHotKeyExistsErr) {
                issues[item.id] = "This shortcut is already in use."
            } else {
                issues[item.id] = "macOS couldn’t register this shortcut."
            }
        }
        conflicts = FramebarShortcutAction.all.compactMap { item in
            issues[item.id].map { item.title + " — " + $0 }
        }
        FramebarShortcutStatus.shared.errors = issues
    }

    deinit {
        registrations.forEach { UnregisterEventHotKey($0) }
        if let handler { RemoveEventHandler(handler) }
    }
}
