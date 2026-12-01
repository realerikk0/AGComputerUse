import AppKit
import CoreGraphics
import Foundation

/// Explicit opt-in (`allow_foreground: true`) Tier 3 fallback that briefly activates
/// the target window, dispatches a hardware-level HID event, and restores both the
/// previous cursor coordinates and previous frontmost application.
/// Strictly serialized so concurrent Tier 3 calls never clobber restore state.
@MainActor
public final class Tier3ForegroundInput {
    private static let shared = Tier3ForegroundInput()

    private var busy = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init() {}

    private func acquireTurn() async {
        if !busy {
            busy = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    private func releaseTurn() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            busy = false
        }
    }

    private func withActivatedWindowAndRestore(
        windowInfo: WindowInfoDTO,
        body: (CGEventSource) async throws -> Void
    ) async throws {
        await acquireTurn()
        defer { releaseTurn() }

        let previousApp = NSWorkspace.shared.frontmostApplication
        let previousMouse = CGEvent(source: nil)?.location

        defer {
            if let prevPt = previousMouse {
                CGWarpMouseCursorPosition(prevPt)
                CGAssociateMouseAndMouseCursorPosition(1)
            }
            if let prevApp = previousApp, prevApp.processIdentifier != windowInfo.pid {
                NSApp.yieldActivation(to: prevApp)
                _ = prevApp.activate()
            }
        }

        if let targetApp = NSRunningApplication(processIdentifier: windowInfo.pid) {
            NSApp.yieldActivation(to: targetApp)
            _ = targetApp.activate()
        }
        await Tier1AXExecutor.raiseWindow(pid: windowInfo.pid, windowInfo: windowInfo)
        try? await Task.sleep(for: .milliseconds(120))

        guard let source = CGEventSource(stateID: .hidSystemState) else {
            throw DaemonRpcError.internalError("Failed to create HID CGEventSource.")
        }

        try await body(source)
        try? await Task.sleep(for: .milliseconds(60))
    }

    public static func clickWithRestore(
        windowInfo: WindowInfoDTO,
        screenPoint: CGPoint,
        button: MouseButtonKind,
        clickCount: Int,
        modifiers: CGEventFlags
    ) async throws {
        try await shared.withActivatedWindowAndRestore(windowInfo: windowInfo) { source in
            CGWarpMouseCursorPosition(screenPoint)
            CGAssociateMouseAndMouseCursorPosition(1)

            let clamped = min(max(1, clickCount), 3)
            for i in 1...clamped {
                guard let down = CGEvent(mouseEventSource: source, mouseType: button.downType, mouseCursorPosition: screenPoint, mouseButton: button.cgButton),
                      let up = CGEvent(mouseEventSource: source, mouseType: button.upType, mouseCursorPosition: screenPoint, mouseButton: button.cgButton) else {
                    throw DaemonRpcError.internalError("Failed to construct HID mouse CGEvent.")
                }
                down.flags = modifiers
                up.flags = modifiers
                down.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                up.setIntegerValueField(.mouseEventClickState, value: Int64(i))
                down.post(tap: .cghidEventTap)
                try? await Task.sleep(for: .milliseconds(20))
                up.post(tap: .cghidEventTap)
                if i < clamped {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }
    }

    public static func typeUnicodeTextWithRestore(
        windowInfo: WindowInfoDTO,
        focusClickScreenPoint: CGPoint?,
        text: String,
        clearExisting: Bool,
        submit: Bool
    ) async throws {
        let selectAllKeyCode: CGKeyCode = clearExisting
            ? ((try? await KeyCodeTable.resolveKeyCode(for: "a")) ?? 0)
            : 0

        try await shared.withActivatedWindowAndRestore(windowInfo: windowInfo) { source in
            if let pt = focusClickScreenPoint {
                CGWarpMouseCursorPosition(pt)
                CGAssociateMouseAndMouseCursorPosition(1)
                if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
                   let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    down.setIntegerValueField(.mouseEventClickState, value: 1)
                    up.setIntegerValueField(.mouseEventClickState, value: 1)
                    down.post(tap: .cghidEventTap)
                    try? await Task.sleep(for: .milliseconds(15))
                    up.post(tap: .cghidEventTap)
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }

            if clearExisting {
                try await postHIDKey(source: source, keyCode: selectAllKeyCode, flags: .maskCommand)
                try? await Task.sleep(for: .milliseconds(15))
                try await postHIDKey(source: source, keyCode: 51, flags: [])
                try? await Task.sleep(for: .milliseconds(15))
            }

            var utf16Buffer: [UniChar] = []
            utf16Buffer.reserveCapacity(16)
            let scalars = Array(text.unicodeScalars)
            var idx = 0
            while idx < scalars.count {
                let scalar = scalars[idx]
                if scalar == "\r" || scalar == "\n" {
                    if !utf16Buffer.isEmpty {
                        try await postHIDUnicodeChunk(source: source, chars: utf16Buffer)
                        utf16Buffer.removeAll(keepingCapacity: true)
                    }
                    try await postHIDKey(source: source, keyCode: 36, flags: [])
                    if scalar == "\r" && (idx + 1) < scalars.count && scalars[idx + 1] == "\n" {
                        idx += 2
                    } else {
                        idx += 1
                    }
                    continue
                }
                let units = Array(scalar.utf16)
                if utf16Buffer.count + units.count > 16 {
                    try await postHIDUnicodeChunk(source: source, chars: utf16Buffer)
                    utf16Buffer.removeAll(keepingCapacity: true)
                }
                utf16Buffer.append(contentsOf: units)
                idx += 1
            }
            if !utf16Buffer.isEmpty {
                try await postHIDUnicodeChunk(source: source, chars: utf16Buffer)
            }
            if submit {
                try? await Task.sleep(for: .milliseconds(15))
                try await postHIDKey(source: source, keyCode: 36, flags: [])
            }
        }
    }

    public static func sendKeyWithRestore(
        windowInfo: WindowInfoDTO,
        keyCode: CGKeyCode,
        modifiers: CGEventFlags,
        repeatCount: Int
    ) async throws {
        try await shared.withActivatedWindowAndRestore(windowInfo: windowInfo) { source in
            let count = min(max(1, repeatCount), 20)
            for i in 0..<count {
                try await postHIDKey(source: source, keyCode: keyCode, flags: modifiers)
                if i + 1 < count {
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
        }
    }

    public static func scrollWithRestore(
        windowInfo: WindowInfoDTO,
        screenPoint: CGPoint,
        deltaX: Double,
        deltaY: Double
    ) async throws {
        let wheelY = (-deltaY).clampedInt32()
        let wheelX = (-deltaX).clampedInt32()

        try await shared.withActivatedWindowAndRestore(windowInfo: windowInfo) { source in
            CGWarpMouseCursorPosition(screenPoint)
            CGAssociateMouseAndMouseCursorPosition(1)
            guard let scrollEvent = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: wheelY,
                wheel2: wheelX,
                wheel3: 0
            ) else {
                throw DaemonRpcError.internalError("Failed to construct HID scrollWheel CGEvent.")
            }
            scrollEvent.location = screenPoint
            scrollEvent.post(tap: .cghidEventTap)
        }
    }

    private static func postHIDKey(source: CGEventSource, keyCode: CGKeyCode, flags: CGEventFlags) async throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw DaemonRpcError.internalError("Failed to construct HID keyboard CGEvent.")
        }
        down.flags = flags
        up.flags = flags
        down.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(12))
        up.post(tap: .cghidEventTap)
    }

    private static func postHIDUnicodeChunk(source: CGEventSource, chars: [UniChar]) async throws {
        guard !chars.isEmpty else { return }
        var mutableChars = chars
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            throw DaemonRpcError.internalError("Failed to allocate HID Unicode CGEvent.")
        }
        down.flags = []
        up.flags = []
        down.keyboardSetUnicodeString(stringLength: mutableChars.count, unicodeString: &mutableChars)
        up.keyboardSetUnicodeString(stringLength: mutableChars.count, unicodeString: &mutableChars)
        down.post(tap: .cghidEventTap)
        up.post(tap: .cghidEventTap)
        try? await Task.sleep(for: .milliseconds(8))
    }
}
