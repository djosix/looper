import Foundation
import AppKit

enum ActionKind: String, Codable, CaseIterable {
    case primary, stop, mute, undoRedo, undo, redo, clear, select
    case allStartStop, clearAll, selectNext, selectPrev
    case toggleClick, toggleMonitor, toggleSync
    case volume, masterVolume, monitorLevel

    var isContinuous: Bool { self == .volume || self == .masterVolume || self == .monitorLevel }
    var isTrackAction: Bool {
        switch self {
        case .primary, .stop, .mute, .undoRedo, .undo, .redo, .clear, .select, .volume: return true
        default: return false
        }
    }

    var label: String {
        switch self {
        case .primary: return "REC/DUB/PLAY"
        case .stop: return "STOP"
        case .mute: return "MUTE"
        case .undoRedo: return "UNDO/REDO"
        case .undo: return "UNDO"
        case .redo: return "REDO"
        case .clear: return "CLEAR"
        case .select: return "SELECT"
        case .allStartStop: return "ALL START/STOP"
        case .clearAll: return "CLEAR ALL"
        case .selectNext: return "NEXT TRACK"
        case .selectPrev: return "PREV TRACK"
        case .toggleClick: return "CLICK ON/OFF"
        case .toggleMonitor: return "MONITOR ON/OFF"
        case .toggleSync: return "SYNC ON/OFF"
        case .volume: return "VOLUME"
        case .masterVolume: return "MASTER VOLUME"
        case .monitorLevel: return "MONITOR LEVEL"
        }
    }

    var engineCommand: CommandKind? {
        switch self {
        case .primary: return .primary
        case .stop: return .stop
        case .mute: return .mute
        case .undoRedo: return .undoRedo
        case .undo: return .undo
        case .redo: return .redo
        case .clear: return .clear
        case .select: return .select
        case .allStartStop: return .allStartStop
        case .clearAll: return .clearAll
        case .selectNext: return .selectNext
        case .selectPrev: return .selectPrev
        default: return nil
        }
    }
}

struct ControlAction: Codable, Hashable {
    var kind: ActionKind
    var track: Int = -1        // -1 = selected track (track actions) or global

    var description: String {
        if kind.isTrackAction {
            return track >= 0 ? "Track \(track + 1) \(kind.label)" : "Selected \(kind.label)"
        }
        return kind.label
    }
}

enum Gesture: String, Codable, CaseIterable {
    case press, hold
}

enum Trigger: Codable, Hashable {
    case key(code: UInt16, mods: UInt)
    case note(channel: UInt8, number: UInt8)
    case cc(channel: UInt8, number: UInt8)
    case program(channel: UInt8, number: UInt8)

    var isMIDI: Bool {
        if case .key = self { return false }
        return true
    }

    var isCC: Bool {
        if case .cc = self { return true }
        return false
    }

    var description: String {
        switch self {
        case let .key(code, mods): return KeyNames.describe(code: code, mods: mods)
        case let .note(ch, n): return "Note \(n) · ch\(ch + 1)"
        case let .cc(ch, n): return "CC \(n) · ch\(ch + 1)"
        case let .program(ch, n): return "PC \(n) · ch\(ch + 1)"
        }
    }

    var shortLabel: String {
        switch self {
        case let .key(code, mods): return KeyNames.describe(code: code, mods: mods)
        case let .note(_, n): return "N\(n)"
        case let .cc(_, n): return "CC\(n)"
        case let .program(_, n): return "PC\(n)"
        }
    }
}

struct ControlBinding: Codable, Identifiable, Hashable {
    var id = UUID()
    var trigger: Trigger
    var gesture: Gesture
    var action: ControlAction
    /// Latching pedals send a new value on every press (127, 0, 127 …): treat every change as a press.
    var ccToggle = false
}

enum KeyNames {
    static let modsMask: UInt = NSEvent.ModifierFlags([.shift, .control, .option, .command]).rawValue

    static let names: [UInt16: String] = [
        18: "1", 19: "2", 20: "3", 21: "4", 23: "5", 22: "6", 26: "7", 28: "8", 25: "9", 29: "0",
        27: "-", 24: "=", 12: "Q", 13: "W", 14: "E", 15: "R", 17: "T", 16: "Y", 32: "U", 34: "I",
        31: "O", 35: "P", 33: "[", 30: "]", 42: "\\", 0: "A", 1: "S", 2: "D", 3: "F", 5: "G", 4: "H",
        38: "J", 40: "K", 37: "L", 41: ";", 39: "'", 6: "Z", 7: "X", 8: "C", 9: "V", 11: "B", 45: "N",
        46: "M", 43: ",", 47: ".", 44: "/", 50: "`", 49: "Space", 36: "Return", 48: "Tab", 51: "Delete",
        53: "Esc", 123: "←", 124: "→", 125: "↓", 126: "↑", 76: "Enter", 117: "Fwd Del",
        122: "F1", 120: "F2", 99: "F3", 118: "F4", 96: "F5", 97: "F6", 98: "F7", 100: "F8",
        101: "F9", 109: "F10", 103: "F11", 111: "F12",
        82: "Num0", 83: "Num1", 84: "Num2", 85: "Num3", 86: "Num4", 87: "Num5", 88: "Num6",
        89: "Num7", 91: "Num8", 92: "Num9",
    ]

    static func describe(code: UInt16, mods: UInt) -> String {
        let f = NSEvent.ModifierFlags(rawValue: mods)
        var s = ""
        if f.contains(.control) { s += "⌃" }
        if f.contains(.option) { s += "⌥" }
        if f.contains(.shift) { s += "⇧" }
        if f.contains(.command) { s += "⌘" }
        return s + (names[code] ?? "Key\(code)")
    }
}

enum DefaultBindings {
    static let numberRow: [UInt16] = [18, 19, 20, 21, 23, 22, 26, 28]
    static let qRow: [UInt16] = [12, 13, 14, 15, 17, 16, 32, 34]
    static let aRow: [UInt16] = [0, 1, 2, 3, 5, 4, 38, 40]
    static let zRow: [UInt16] = [6, 7, 8, 9, 11, 45, 46, 43]

    /// RC-505 style: one REC/DUB/PLAY key per track (hold = undo/redo), STOP row (hold = clear),
    /// MUTE row, SELECT row; Space / Delete / arrows act on the selected track.
    static func make() -> [ControlBinding] {
        var b: [ControlBinding] = []
        func key(_ code: UInt16, _ g: Gesture, _ kind: ActionKind, _ track: Int = -1) {
            b.append(ControlBinding(trigger: .key(code: code, mods: 0), gesture: g, action: ControlAction(kind: kind, track: track)))
        }
        for t in 0..<8 {
            key(numberRow[t], .press, .primary, t)
            key(numberRow[t], .hold, .undoRedo, t)
            key(qRow[t], .press, .stop, t)
            key(qRow[t], .hold, .clear, t)
            key(aRow[t], .press, .mute, t)
            key(zRow[t], .press, .select, t)
        }
        key(49, .press, .primary)          // Space
        key(49, .hold, .undoRedo)
        key(51, .press, .undoRedo)         // Delete
        key(36, .press, .allStartStop)     // Return
        key(123, .press, .selectPrev)
        key(124, .press, .selectNext)
        key(48, .press, .stop)             // Tab: stop selected (hold = clear)
        key(48, .hold, .clear)
        key(50, .press, .toggleClick)      // `
        return b
    }
}
