// Key mapping for the DeskHop macOS Bridge: macOS keys to the USB HID keyboard reports the other computer gets.
// No system calls here, so it can be tested on its own.

// macOS virtual keycodes (kVK_*, US/ANSI positions) to USB HID keyboard usages (page 0x07)
let hidUsage: [UInt16: UInt8] = [
    0x00: 0x04, 0x0B: 0x05, 0x08: 0x06, 0x02: 0x07, 0x0E: 0x08, 0x03: 0x09, 0x05: 0x0A, 0x04: 0x0B,  // A-H
    0x22: 0x0C, 0x26: 0x0D, 0x28: 0x0E, 0x25: 0x0F, 0x2E: 0x10, 0x2D: 0x11, 0x1F: 0x12, 0x23: 0x13,  // I-P
    0x0C: 0x14, 0x0F: 0x15, 0x01: 0x16, 0x11: 0x17, 0x20: 0x18, 0x09: 0x19, 0x0D: 0x1A, 0x07: 0x1B,  // Q-X
    0x10: 0x1C, 0x06: 0x1D,                                                                          // Y, Z
    0x12: 0x1E, 0x13: 0x1F, 0x14: 0x20, 0x15: 0x21, 0x17: 0x22, 0x16: 0x23, 0x1A: 0x24, 0x1C: 0x25,  // 1-8
    0x19: 0x26, 0x1D: 0x27,                                                                          // 9, 0
    0x24: 0x28, 0x35: 0x29, 0x33: 0x2A, 0x30: 0x2B, 0x31: 0x2C,           // Return, Esc, Delete (Backspace), Tab, Space
    0x1B: 0x2D, 0x18: 0x2E, 0x21: 0x2F, 0x1E: 0x30, 0x2A: 0x31,           // - = [ ] \
    0x29: 0x33, 0x27: 0x34, 0x32: 0x35, 0x2B: 0x36, 0x2F: 0x37, 0x2C: 0x38,  // ; ' ` , . /
    0x0A: 0x64,                                                           // ISO section key
    0x7A: 0x3A, 0x78: 0x3B, 0x63: 0x3C, 0x76: 0x3D, 0x60: 0x3E, 0x61: 0x3F,  // F1-F6
    0x62: 0x40, 0x64: 0x41, 0x65: 0x42, 0x6D: 0x43, 0x67: 0x44, 0x6F: 0x45,  // F7-F12
    0x69: 0x68, 0x6B: 0x69, 0x71: 0x6A, 0x6A: 0x6B, 0x40: 0x6C, 0x4F: 0x6D, 0x50: 0x6E, 0x5A: 0x6F,  // F13-F20
    0x72: 0x49, 0x73: 0x4A, 0x74: 0x4B, 0x75: 0x4C, 0x77: 0x4D, 0x79: 0x4E,  // Help/Insert, Home, PgUp, Del, End, PgDn
    0x7C: 0x4F, 0x7B: 0x50, 0x7D: 0x51, 0x7E: 0x52,                       // Right, Left, Down, Up
    0x47: 0x53, 0x4B: 0x54, 0x43: 0x55, 0x4E: 0x56, 0x45: 0x57, 0x4C: 0x58,  // Keypad Clear / * - + Enter
    0x53: 0x59, 0x54: 0x5A, 0x55: 0x5B, 0x56: 0x5C, 0x57: 0x5D, 0x58: 0x5E,  // Keypad 1-6
    0x59: 0x5F, 0x5B: 0x60, 0x5C: 0x61, 0x52: 0x62, 0x41: 0x63, 0x51: 0x67,  // Keypad 7-9, 0, ., =
    0x6E: 0x65,                                                           // Context menu
    0x5D: 0x89, 0x5E: 0x87, 0x5F: 0x85, 0x68: 0x90, 0x66: 0x91,           // JIS Yen, Ro, Keypad comma, Kana, Eisu
]

// Modifier keys: macOS keycode -> (bit in a HID-style modifier byte for the Mac's own keys, device-dependent flag
// that tells if it's down). These bits describe the Mac keys; macReportModifiers() turns them into what Windows gets.
let modifierKeys: [UInt16: (bit: UInt8, flag: UInt64)] = [
    0x3B: (0x01, 0x0000_0001),  // Left Control
    0x38: (0x02, 0x0000_0002),  // Left Shift
    0x3A: (0x04, 0x0000_0020),  // Left Option
    0x37: (0x08, 0x0000_0008),  // Left Command
    0x3E: (0x10, 0x0000_2000),  // Right Control
    0x3C: (0x20, 0x0000_0004),  // Right Shift
    0x3D: (0x40, 0x0000_0040),  // Right Option
    0x36: (0x80, 0x0000_0010),  // Right Command
    0x3F: (0x00, 0x0080_0000),  // fn, macOS-only, never sent
]

let controlBits: UInt8 = 0x11, shiftBits: UInt8 = 0x22, optionBits: UInt8 = 0x44, commandBits: UInt8 = 0x88

let capsLockKeycode: UInt16 = 0x39
let capsLockUsage: UInt8 = 0x39

let switchKeycode: UInt16 = 0x28  // K, with Ctrl+Option+Command switches back to this Mac

/// A USB HID keyboard report: modifier byte and up to 6 keys.
struct Report: Equatable {
    var modifier: UInt8
    var keys: [UInt8]
}

/// Pause before pressing a key right after the modifiers changed, so the new modifiers have settled on the other
/// computer. Without it Windows sometimes misses the first Alt+Tab of a Cmd+Tab.
let modifierSettleDelay = 0.015

/// Reports to send to get from `last` to `target`, and whether to pause for `modifierSettleDelay` before each one.
/// When modifiers change together with keys, the change is split like a person would type it: release keys, release
/// modifiers, press modifiers, then press keys. In a single report Windows may apply a key press before the modifier
/// change, turning e.g. Ctrl -> Alt+Tab into Ctrl+Tab.
func reportSteps(from last: Report?, to target: Report) -> [(report: Report, settle: Bool)] {
    guard let last, last != target else { return last == nil ? [(target, false)] : [] }
    guard last.modifier != target.modifier else { return [(target, false)] }

    var steps: [(report: Report, settle: Bool)] = []
    var current = last
    func add(_ report: Report, settle: Bool = false) {
        guard report != current else { return }
        steps.append((report, settle))
        current = report
    }

    let kept = last.keys.filter { target.keys.contains($0) }
    add(Report(modifier: last.modifier, keys: kept))
    add(Report(modifier: last.modifier & target.modifier, keys: kept))
    add(Report(modifier: target.modifier, keys: kept))
    add(target, settle: true)
    return steps
}

/// A key held down on the other computer, translated when it went down.
struct HeldKey: Equatable {
    let keycode: UInt16
    let usage: UInt8
    var removeModifiers: UInt8 = 0  // Output modifiers this key drops (e.g. Ctrl for Cmd+Left -> Home)
    var addModifiers: UInt8 = 0     // Output modifiers this key adds (e.g. Alt for Cmd+Q -> Alt+F4)
}

/// What the Mac's keys held for the other computer turn into.
struct KeyboardState {
    var macModifiers: UInt8 = 0  // Mac modifier keys held down (modifierKeys bits)
    var heldKeys: [HeldKey] = [] // Other keys held down, in press order
    var altTab = false           // Cmd+Tab started: Command acts as Alt until it's released
    var optionUsed = false       // A key that keeps Alt was pressed while Option is held

    /// Ctrl+Option+Command (either side) with K switches back to this Mac.
    var isSwitchCombination: Bool {
        macModifiers & controlBits != 0 && macModifiers & optionBits != 0 && macModifiers & commandBits != 0
    }

    /// Mac-style mapping: Command -> Ctrl (Alt during Cmd+Tab), Control -> Windows key, Option -> Alt, Shift -> Shift,
    /// then the changes of translated keys.
    var reportModifiers: UInt8 {
        let m = macModifiers
        // Windows opens an app's menus when Alt is pressed and released alone, so Option is only sent as Alt
        // once a key that uses it is pressed.
        var out = m & shiftBits
        if optionUsed { out |= m & optionBits }
        if m & 0x01 != 0 { out |= 0x08 }
        if m & 0x10 != 0 { out |= 0x80 }
        if m & 0x08 != 0 { out |= altTab ? 0x04 : 0x01 }
        if m & 0x80 != 0 { out |= altTab ? 0x40 : 0x10 }
        for key in heldKeys { out = (out & ~key.removeModifiers) | key.addModifiers }
        return out
    }

    var reportKeys: [UInt8] {
        var keys: [UInt8] = []
        for key in heldKeys where !keys.contains(key.usage) { keys.append(key.usage) }
        return keys
    }

    mutating func modifierChanged(bit: UInt8, isDown: Bool) {
        if isDown {
            macModifiers |= bit
        } else {
            macModifiers &= ~bit
        }
        if macModifiers & commandBits == 0 { altTab = false }
        if macModifiers & optionBits == 0 { optionUsed = false }
    }

    /// Returns false for keys the other computer has no use for.
    mutating func keyDown(_ keycode: UInt16) -> Bool {
        guard let usage = hidUsage[keycode] else { return false }
        heldKeys.append(translate(keycode, usage))
        return true
    }

    mutating func keyUp(_ keycode: UInt16) {
        heldKeys.removeAll { $0.keycode == keycode }
    }

    mutating func releaseAll() {
        self = KeyboardState()
    }

    /// Mac shortcuts turned into their Windows equivalents, decided when the key goes down.
    private mutating func translate(_ keycode: UInt16, _ usage: UInt8) -> HeldKey {
        let command = macModifiers & commandBits != 0
        let option = macModifiers & optionBits != 0
        var key = HeldKey(keycode: keycode, usage: usage)

        switch keycode {
        case 0x30 where command:                      // Cmd+Tab -> Alt+Tab
            altTab = true
        case 0x0C where command:                      // Cmd+Q -> Alt+F4
            key = HeldKey(keycode: keycode, usage: 0x3D, removeModifiers: 0x11, addModifiers: 0x04)
        case 0x7B where command, 0x7C where command:  // Cmd+Left/Right -> Home/End
            key = HeldKey(keycode: keycode, usage: keycode == 0x7B ? 0x4A : 0x4D, removeModifiers: 0x11)
        case 0x7E where command, 0x7D where command:  // Cmd+Up/Down -> Ctrl+Home/End
            key = HeldKey(keycode: keycode, usage: keycode == 0x7E ? 0x4A : 0x4D)
        case 0x7B where option, 0x7C where option, 0x33 where option:  // Option+Left/Right/Delete -> Ctrl+...
            key.removeModifiers = 0x44
            key.addModifiers = 0x01
            return key
        default:
            break
        }
        if option { optionUsed = true }
        return key
    }
}
