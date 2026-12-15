import Carbon.HIToolbox
import Foundation
import SightlineKit

/// A global keyboard shortcut. `modifiers` uses Carbon masks (cmdKey, shiftKey, optionKey, controlKey).
public struct HotKey: Codable, Equatable, Sendable {
    public static let command: UInt32 = 0x100
    public static let shift: UInt32 = 0x200
    public static let option: UInt32 = 0x800
    public static let control: UInt32 = 0x1000

    public var keyCode: UInt32
    public var modifiers: UInt32

    public init(keyCode: UInt32, modifiers: UInt32) { self.keyCode = keyCode; self.modifiers = modifiers }

    /// Control + Option + Space.
    public static let `default` = HotKey(keyCode: 49, modifiers: control | option)

    /// Human-readable, e.g. "⌃⌥Space".
    public var description: String {
        var s = ""
        if modifiers & HotKey.control != 0 { s += "⌃" }
        if modifiers & HotKey.option != 0 { s += "⌥" }
        if modifiers & HotKey.shift != 0 { s += "⇧" }
        if modifiers & HotKey.command != 0 { s += "⌘" }
        return s + (HotKey.keyNames[keyCode] ?? "Key\(keyCode)")
    }

    private static let keyNames: [UInt32: String] = {
        var m: [UInt32: String] = [49: "Space", 36: "Return", 48: "Tab", 53: "Esc", 51: "Delete",
                                   123: "←", 124: "→", 125: "↓", 126: "↑"]
        let letters: [(UInt32, String)] = [(0, "A"), (11, "B"), (8, "C"), (2, "D"), (14, "E"), (3, "F"), (5, "G"), (4, "H"),
                                           (34, "I"), (38, "J"), (40, "K"), (37, "L"), (46, "M"), (45, "N"), (31, "O"),
                                           (35, "P"), (12, "Q"), (15, "R"), (1, "S"), (17, "T"), (32, "U"), (9, "V"),
                                           (13, "W"), (7, "X"), (16, "Y"), (6, "Z"),
                                           (18, "1"), (19, "2"), (20, "3"), (21, "4"), (23, "5"), (22, "6"), (26, "7"),
                                           (28, "8"), (25, "9"), (29, "0")]
        for (k, v) in letters { m[k] = v }
        let fkeys: [UInt32] = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        for (i, k) in fkeys.enumerated() { m[k] = "F\(i + 1)" }
        return m
    }()
}

@MainActor
public protocol HotKeyRegistering: AnyObject {
    /// Returns nil when the shortcut cannot be registered (e.g. already taken). Releasing the token unregisters.
    func register(_ hotKey: HotKey, handler: @escaping @MainActor () -> Void) -> ObserverToken?
}

/// Carbon `RegisterEventHotKey`: works without Accessibility or Input Monitoring permission.
@MainActor
public final class CarbonHotKeys: HotKeyRegistering {
    private static var handlers: [UInt32: @MainActor () -> Void] = [:]
    private static var nextID: UInt32 = 1
    private static var installed = false
    private static let signature: OSType = 0x53_4C_4B_48 // 'SLKH'

    public init() {}

    private static func installHandlerIfNeeded() {
        guard !installed else { return }
        installed = true
        var spec = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        InstallEventHandler(GetApplicationEventTarget(), { _, event, _ in
            var id = EventHotKeyID()
            let status = GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                           nil, MemoryLayout<EventHotKeyID>.size, nil, &id)
            if status == noErr {
                let n = id.id
                DispatchQueue.main.async { MainActor.assumeIsolated { CarbonHotKeys.handlers[n]?() } }
            }
            return noErr
        }, 1, &spec, nil, nil)
    }

    public func register(_ hotKey: HotKey, handler: @escaping @MainActor () -> Void) -> ObserverToken? {
        Self.installHandlerIfNeeded()
        let n = Self.nextID
        Self.nextID += 1
        var ref: EventHotKeyRef?
        let status = RegisterEventHotKey(hotKey.keyCode, hotKey.modifiers, EventHotKeyID(signature: Self.signature, id: n),
                                         GetApplicationEventTarget(), 0, &ref)
        guard status == noErr, let ref else { return nil }
        Self.handlers[n] = handler
        let box = UncheckedBox(ref)
        return ObserverToken {
            UnregisterEventHotKey(box.value)
            Task { @MainActor in CarbonHotKeys.handlers[n] = nil }
        }
    }
}

private final class UncheckedBox<T>: @unchecked Sendable {
    let value: T
    init(_ v: T) { value = v }
}
