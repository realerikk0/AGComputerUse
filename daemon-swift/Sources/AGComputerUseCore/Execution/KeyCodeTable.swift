import Carbon.HIToolbox
import CoreGraphics
import Foundation

public enum KeyCodeTable {
    public static func parseModifiers(_ names: [String]) throws -> CGEventFlags {
        var flags: CGEventFlags = []
        for raw in names {
            switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
            case "cmd", "command", "meta", "super":
                flags.insert(.maskCommand)
            case "shift":
                flags.insert(.maskShift)
            case "alt", "option", "opt":
                flags.insert(.maskAlternate)
            case "ctrl", "control":
                flags.insert(.maskControl)
            case "":
                continue
            default:
                throw DaemonRpcError.invalidParams(
                    "Unsupported modifier '\(raw)'. Expected one of: cmd, shift, alt, ctrl."
                )
            }
        }
        return flags
    }

    /// Synchronous keycode lookup (handles special keys + US-ANSI fallback; preserves literal space `" "`).
    public static func keyCode(for name: String) throws -> CGKeyCode {
        if name == " " {
            return 49
        }
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let code = mapping[key] {
            return code
        }
        throw DaemonRpcError.invalidParams(
            "Unsupported key name '\(name)'. Use standard key names such as 'enter', 'tab', 'escape', 'backspace', 'up', 'down', 'left', 'right', 'f1'..'f12', or single characters 'a'..'z', '0'..'9'."
        )
    }

    /// Layout-aware keycode resolution: queries the user's active ASCII-capable macOS keyboard layout
    /// on `@MainActor` (preventing AZERTY/QWERTZ shortcut mismatches like `Cmd+A` becoming `Cmd+Q`),
    /// falling back cleanly to the US-ANSI table.
    public static func resolveKeyCode(for name: String) async throws -> CGKeyCode {
        if name == " " {
            return 49
        }
        let key = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if key.count == 1, let scalar = key.unicodeScalars.first, scalar.isASCII,
           !specialKeys.contains(key) {
            if let layoutCode = await MainActor.run(body: { Self.dynamicLayoutKeyCode(forLowercasedAscii: key) }) {
                return layoutCode
            }
        }
        return try keyCode(for: name)
    }

    @MainActor
    private static func dynamicLayoutKeyCode(forLowercasedAscii target: String) -> CGKeyCode? {
        guard let source = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let rawLayout = TISGetInputSourceProperty(source, kTISPropertyUnicodeKeyLayoutData) else {
            return nil
        }
        let dataRef = Unmanaged<CFData>.fromOpaque(rawLayout).takeUnretainedValue()
        guard let ptr = CFDataGetBytePtr(dataRef) else { return nil }
        let layoutPtr = UnsafeRawPointer(ptr).assumingMemoryBound(to: UCKeyboardLayout.self)
        let kbdType = UInt32(LMGetKbdType())

        for code in UInt16(0)..<UInt16(128) {
            var deadKeyState: UInt32 = 0
            var chars = [UniChar](repeating: 0, count: 4)
            var length = 0
            let status = UCKeyTranslate(
                layoutPtr,
                code,
                UInt16(kUCKeyActionDisplay),
                0,
                kbdType,
                OptionBits(kUCKeyTranslateNoDeadKeysBit),
                &deadKeyState,
                chars.count,
                &length,
                &chars
            )
            if status == noErr && length > 0 {
                let produced = String(utf16CodeUnits: chars, count: length).lowercased()
                if produced == target {
                    return CGKeyCode(code)
                }
            }
        }
        return nil
    }

    private static let specialKeys: Set<String> = [
        "return", "enter", "tab", "space", "backspace", "delete",
        "forwarddelete", "del", "escape", "esc",
        "left", "arrowleft", "right", "arrowright", "down", "arrowdown", "up", "arrowup",
        "home", "end", "pageup", "pagedown",
        "f1", "f2", "f3", "f4", "f5", "f6", "f7", "f8", "f9", "f10", "f11", "f12"
    ]

    private static let mapping: [String: CGKeyCode] = [
        // Special & navigation keys
        "return": 36,
        "enter": 36,
        "tab": 48,
        "space": 49,
        " ": 49,
        "backspace": 51,
        "delete": 51,
        "forwarddelete": 117,
        "del": 117,
        "escape": 53,
        "esc": 53,
        "left": 123,
        "arrowleft": 123,
        "right": 124,
        "arrowright": 124,
        "down": 125,
        "arrowdown": 125,
        "up": 126,
        "arrowup": 126,
        "home": 115,
        "end": 119,
        "pageup": 116,
        "pagedown": 121,

        // Function keys
        "f1": 122,
        "f2": 120,
        "f3": 99,
        "f4": 118,
        "f5": 96,
        "f6": 97,
        "f7": 98,
        "f8": 100,
        "f9": 101,
        "f10": 109,
        "f11": 103,
        "f12": 111,

        // ANSI letters (fallback when TIS layout query is unavailable)
        "a": 0, "s": 1, "d": 2, "f": 3, "h": 4, "g": 5, "z": 6, "x": 7,
        "c": 8, "v": 9, "b": 11, "q": 12, "w": 13, "e": 14, "r": 15,
        "y": 16, "t": 17, "o": 31, "u": 32, "i": 34, "p": 35, "l": 37,
        "j": 38, "k": 40, "n": 45, "m": 46,

        // ANSI digits & symbols
        "1": 18, "2": 19, "3": 20, "4": 21, "6": 22, "5": 23,
        "=": 24, "9": 25, "7": 26, "-": 27, "8": 28, "0": 29,
        "]": 30, "[": 33, "'": 39, ";": 41, "\\": 42, ",": 43,
        "/": 44, ".": 47, "`": 50
    ]
}
