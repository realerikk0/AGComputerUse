import CoreGraphics
import Foundation

public enum MouseButtonKind: String, Sendable {
    case left = "left"
    case right = "right"
    case middle = "middle"

    public var cgButton: CGMouseButton {
        switch self {
        case .left: return .left
        case .right: return .right
        case .middle: return .center
        }
    }

    public var downType: CGEventType {
        switch self {
        case .left: return .leftMouseDown
        case .right: return .rightMouseDown
        case .middle: return .otherMouseDown
        }
    }

    public var upType: CGEventType {
        switch self {
        case .left: return .leftMouseUp
        case .right: return .rightMouseUp
        case .middle: return .otherMouseUp
        }
    }
}

/// Serializes Tier 2 background input bursts so scoped `SLPSPostEventRecordTo` focus-without-raise
/// packets and `CGEvent.postToPid` sequences never interleave across requests.
public actor BackgroundInputActor {
    public static let shared = BackgroundInputActor()

    // CoreGraphics / SkyLight window-targeting fields on CGEvent:
    // - Field 51 (`CGSEventRecord.window`) populates `NSEvent.windowNumber` inside the target AppKit/SwiftUI process!
    // - Fields 91 & 92 populate `kCGMouseEventWindowUnderMousePointer` metadata.
    private static let cgsWindowNumberField = CGEventField(rawValue: 51)!
    private static let windowUnderPointerField = CGEventField(rawValue: 91)!
    private static let windowUnderPointerHandlerField = CGEventField(rawValue: 92)!

    private init() {}

    /// Executes `body` inside a scoped synthetic window-focus burst ONLY when the target app is
    /// not already active/frontmost, waiting briefly before unfocusing so trailing events settle.
    private func withSyntheticFocusIfNeeded(
        pid: pid_t,
        windowId: UInt32,
        isTargetFrontmost: Bool,
        settleBeforeFocusMs: UInt64 = 12,
        body: () async throws -> Void
    ) async throws -> String {
        if isTargetFrontmost {
            try await body()
            return "tier2_cgevent_pid"
        }

        let usedSkyLightFocus = SkyLightBridge.shared.postSyntheticWindowFocus(
            pid: pid,
            windowId: windowId,
            focused: true
        )
        if usedSkyLightFocus {
            try? await Task.sleep(for: .milliseconds(Int(settleBeforeFocusMs)))
        }

        var caughtError: Error?
        do {
            try await body()
        } catch {
            caughtError = error
        }

        if usedSkyLightFocus {
            // Brief settle delay before unfocusing so target AppKit/Electron event loops process
            // the trailing mouseUp/keyUp while the window still holds synthetic focus.
            try? await Task.sleep(for: .milliseconds(15))
            _ = SkyLightBridge.shared.postSyntheticWindowFocus(
                pid: pid,
                windowId: windowId,
                focused: false
            )
        }

        if let caughtError {
            throw caughtError
        }
        return usedSkyLightFocus ? "tier2_skylight_bg" : "tier2_cgevent_pid"
    }

    public func click(
        pid: pid_t,
        windowId: UInt32,
        screenPoint: CGPoint,
        button: MouseButtonKind,
        clickCount: Int,
        modifiers: CGEventFlags,
        isTargetFrontmost: Bool = false
    ) async throws -> String {
        guard let source = CGEventSource(stateID: .privateState) else {
            throw DaemonRpcError.internalError("Failed to allocate CGEventSource(.privateState).")
        }

        return try await withSyntheticFocusIfNeeded(
            pid: pid,
            windowId: windowId,
            isTargetFrontmost: isTargetFrontmost,
            settleBeforeFocusMs: 12
        ) {
            // Hover / move event inside target window without moving physical cursor
            if let moveEvent = CGEvent(
                mouseEventSource: source,
                mouseType: .mouseMoved,
                mouseCursorPosition: screenPoint,
                mouseButton: .left
            ) {
                Self.stampWindowFields(moveEvent, windowId: windowId, modifiers: modifiers)
                _ = SkyLightBridge.shared.postEvent(toPid: pid, event: moveEvent)
            }

            let clampedClicks = min(max(1, clickCount), 3)
            for currentClick in 1...clampedClicks {
                guard let down = CGEvent(
                    mouseEventSource: source,
                    mouseType: button.downType,
                    mouseCursorPosition: screenPoint,
                    mouseButton: button.cgButton
                ),
                let up = CGEvent(
                    mouseEventSource: source,
                    mouseType: button.upType,
                    mouseCursorPosition: screenPoint,
                    mouseButton: button.cgButton
                ) else {
                    throw DaemonRpcError.internalError("Failed to construct background mouse CGEvent.")
                }

                Self.stampWindowFields(down, windowId: windowId, modifiers: modifiers)
                down.setIntegerValueField(.mouseEventClickState, value: Int64(currentClick))

                Self.stampWindowFields(up, windowId: windowId, modifiers: modifiers)
                up.setIntegerValueField(.mouseEventClickState, value: Int64(currentClick))

                _ = SkyLightBridge.shared.postEvent(toPid: pid, event: down)
                try? await Task.sleep(for: .milliseconds(18))
                _ = SkyLightBridge.shared.postEvent(toPid: pid, event: up)

                if currentClick < clampedClicks {
                    try? await Task.sleep(for: .milliseconds(25))
                }
            }
        }
    }

    public func typeUnicodeText(
        pid: pid_t,
        windowId: UInt32,
        focusClickScreenPoint: CGPoint?,
        text: String,
        clearExisting: Bool,
        submit: Bool,
        isTargetFrontmost: Bool = false
    ) async throws -> String {
        guard let source = CGEventSource(stateID: .privateState) else {
            throw DaemonRpcError.internalError("Failed to allocate CGEventSource(.privateState).")
        }

        // Resolve layout-aware keyCode for 'a' (prevents Cmd+A -> Cmd+Q on AZERTY keyboards!)
        let selectAllKeyCode: CGKeyCode = clearExisting
            ? ((try? await KeyCodeTable.resolveKeyCode(for: "a")) ?? 0)
            : 0

        return try await withSyntheticFocusIfNeeded(
            pid: pid,
            windowId: windowId,
            isTargetFrontmost: isTargetFrontmost,
            settleBeforeFocusMs: 15
        ) {
            // If an element center was provided (e.g. non-AX-settable Electron input), click it first inside the same focus scope
            if let pt = focusClickScreenPoint {
                if let down = CGEvent(mouseEventSource: source, mouseType: .leftMouseDown, mouseCursorPosition: pt, mouseButton: .left),
                   let up = CGEvent(mouseEventSource: source, mouseType: .leftMouseUp, mouseCursorPosition: pt, mouseButton: .left) {
                    Self.stampWindowFields(down, windowId: windowId, modifiers: [])
                    Self.stampWindowFields(up, windowId: windowId, modifiers: [])
                    down.setIntegerValueField(.mouseEventClickState, value: 1)
                    up.setIntegerValueField(.mouseEventClickState, value: 1)
                    _ = SkyLightBridge.shared.postEvent(toPid: pid, event: down)
                    try? await Task.sleep(for: .milliseconds(15))
                    _ = SkyLightBridge.shared.postEvent(toPid: pid, event: up)
                    try? await Task.sleep(for: .milliseconds(20))
                }
            }

            if clearExisting {
                try await postKeyChordInternal(source: source, pid: pid, windowId: windowId, keyCode: selectAllKeyCode, flags: .maskCommand) // Cmd+A
                try? await Task.sleep(for: .milliseconds(15))
                try await postKeyChordInternal(source: source, pid: pid, windowId: windowId, keyCode: 51, flags: []) // Backspace
                try? await Task.sleep(for: .milliseconds(15))
            }

            // Chunk by Unicode scalars (each scalar is <= 2 UTF-16 units) so chunks never exceed
            // macOS CGEventKeyboardSetUnicodeString's 20-UniChar cap and never split surrogate pairs.
            var utf16Buffer: [UniChar] = []
            utf16Buffer.reserveCapacity(16)

            let scalars = Array(text.unicodeScalars)
            var idx = 0
            while idx < scalars.count {
                let scalar = scalars[idx]
                if scalar == "\r" || scalar == "\n" {
                    if !utf16Buffer.isEmpty {
                        try await postUnicodeChunk(source: source, pid: pid, windowId: windowId, chars: utf16Buffer)
                        utf16Buffer.removeAll(keepingCapacity: true)
                    }
                    try await postKeyChordInternal(source: source, pid: pid, windowId: windowId, keyCode: 36, flags: [])
                    if scalar == "\r" && (idx + 1) < scalars.count && scalars[idx + 1] == "\n" {
                        idx += 2
                    } else {
                        idx += 1
                    }
                    continue
                }

                let units = Array(scalar.utf16)
                if utf16Buffer.count + units.count > 16 {
                    try await postUnicodeChunk(source: source, pid: pid, windowId: windowId, chars: utf16Buffer)
                    utf16Buffer.removeAll(keepingCapacity: true)
                }
                utf16Buffer.append(contentsOf: units)
                idx += 1
            }

            if !utf16Buffer.isEmpty {
                try await postUnicodeChunk(source: source, pid: pid, windowId: windowId, chars: utf16Buffer)
                utf16Buffer.removeAll(keepingCapacity: true)
            }

            if submit {
                try? await Task.sleep(for: .milliseconds(15))
                try await postKeyChordInternal(source: source, pid: pid, windowId: windowId, keyCode: 36, flags: [])
            }
        }
    }

    public func sendKey(
        pid: pid_t,
        windowId: UInt32,
        keyCode: CGKeyCode,
        modifiers: CGEventFlags,
        repeatCount: Int,
        isTargetFrontmost: Bool = false
    ) async throws -> String {
        guard let source = CGEventSource(stateID: .privateState) else {
            throw DaemonRpcError.internalError("Failed to allocate CGEventSource(.privateState).")
        }

        return try await withSyntheticFocusIfNeeded(
            pid: pid,
            windowId: windowId,
            isTargetFrontmost: isTargetFrontmost,
            settleBeforeFocusMs: 12
        ) {
            let count = min(max(1, repeatCount), 20)
            for i in 0..<count {
                try await postKeyChordInternal(source: source, pid: pid, windowId: windowId, keyCode: keyCode, flags: modifiers)
                if i + 1 < count {
                    try? await Task.sleep(for: .milliseconds(15))
                }
            }
        }
    }

    public func scroll(
        pid: pid_t,
        windowId: UInt32,
        screenPoint: CGPoint,
        deltaX: Double,
        deltaY: Double,
        isTargetFrontmost: Bool = false
    ) async throws -> String {
        guard let source = CGEventSource(stateID: .privateState) else {
            throw DaemonRpcError.internalError("Failed to allocate CGEventSource(.privateState).")
        }

        // Safely clamp deltas into Int32 range to prevent runtime overflow traps.
        // Positive delta_y scrolls DOWN into content -> negative macOS wheel1 pixel delta.
        let wheelY = (-deltaY).clampedInt32()
        let wheelX = (-deltaX).clampedInt32()

        return try await withSyntheticFocusIfNeeded(
            pid: pid,
            windowId: windowId,
            isTargetFrontmost: isTargetFrontmost,
            settleBeforeFocusMs: 8
        ) {
            guard let scrollEvent = CGEvent(
                scrollWheelEvent2Source: source,
                units: .pixel,
                wheelCount: 2,
                wheel1: wheelY,
                wheel2: wheelX,
                wheel3: 0
            ) else {
                throw DaemonRpcError.internalError("Failed to construct scrollWheel CGEvent.")
            }

            scrollEvent.location = screenPoint
            Self.stampWindowFields(scrollEvent, windowId: windowId, modifiers: [])
            _ = SkyLightBridge.shared.postEvent(toPid: pid, event: scrollEvent)
        }
    }

    private func postUnicodeChunk(
        source: CGEventSource,
        pid: pid_t,
        windowId: UInt32,
        chars: [UniChar]
    ) async throws {
        guard !chars.isEmpty else { return }
        var mutableChars = chars
        guard let keyDown = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: true),
              let keyUp = CGEvent(keyboardEventSource: source, virtualKey: 0, keyDown: false) else {
            throw DaemonRpcError.internalError("Failed to allocate Unicode CGEvent.")
        }
        Self.stampWindowFields(keyDown, windowId: windowId, modifiers: [])
        Self.stampWindowFields(keyUp, windowId: windowId, modifiers: [])
        keyDown.keyboardSetUnicodeString(stringLength: mutableChars.count, unicodeString: &mutableChars)
        keyUp.keyboardSetUnicodeString(stringLength: mutableChars.count, unicodeString: &mutableChars)
        _ = SkyLightBridge.shared.postEvent(toPid: pid, event: keyDown)
        _ = SkyLightBridge.shared.postEvent(toPid: pid, event: keyUp)
        try? await Task.sleep(for: .milliseconds(6))
    }

    private func postKeyChordInternal(
        source: CGEventSource,
        pid: pid_t,
        windowId: UInt32,
        keyCode: CGKeyCode,
        flags: CGEventFlags
    ) async throws {
        guard let down = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: true),
              let up = CGEvent(keyboardEventSource: source, virtualKey: keyCode, keyDown: false) else {
            throw DaemonRpcError.internalError("Failed to construct keyboard CGEvent.")
        }
        Self.stampWindowFields(down, windowId: windowId, modifiers: flags)
        Self.stampWindowFields(up, windowId: windowId, modifiers: flags)
        _ = SkyLightBridge.shared.postEvent(toPid: pid, event: down)
        try? await Task.sleep(for: .milliseconds(10))
        _ = SkyLightBridge.shared.postEvent(toPid: pid, event: up)
    }

    private static func stampWindowFields(_ event: CGEvent, windowId: UInt32, modifiers: CGEventFlags) {
        event.flags = modifiers
        event.setIntegerValueField(cgsWindowNumberField, value: Int64(windowId))
        event.setIntegerValueField(windowUnderPointerField, value: Int64(windowId))
        event.setIntegerValueField(windowUnderPointerHandlerField, value: Int64(windowId))
    }
}
