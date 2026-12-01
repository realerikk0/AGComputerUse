import ApplicationServices
import CoreGraphics
import Dispatch
import Foundation

/// Dedicated serial global actor isolating all `AXUIElement` IPC calls and `SnapshotStore` references
/// off `@MainActor` and off Swift's cooperative thread pool.
@globalActor
public actor AXActor: GlobalActor {
    public static let shared = AXActor()

    private let queue = DispatchSerialQueue(
        label: "com.agcomputeruse.daemon.ax-serial",
        qos: .userInitiated
    )

    public nonisolated var unownedExecutor: UnownedSerialExecutor {
        queue.asUnownedSerialExecutor()
    }
}

@AXActor
public enum AXHelpers {
    public static let messagingTimeoutSeconds: Float = 1.5

    public static func createApplicationElement(pid: pid_t) -> AXUIElement {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, messagingTimeoutSeconds)
        return app
    }

    public static func copyAttribute(_ element: AXUIElement, _ attribute: String) -> CFTypeRef? {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        guard err == .success else { return nil }
        return value
    }

    public static func copyAttributeWithError(_ element: AXUIElement, _ attribute: String) -> (CFTypeRef?, AXError) {
        var value: CFTypeRef?
        let err = AXUIElementCopyAttributeValue(element, attribute as CFString, &value)
        return (value, err)
    }

    /// Reads a raw string attribute WITHOUT trimming whitespace or truncating (used for safe text append).
    public static func rawString(_ element: AXUIElement, _ attribute: String) -> String? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        if let str = raw as? String {
            return str
        }
        if CFGetTypeID(raw) == CFAttributedStringGetTypeID() {
            let attrStr = unsafeDowncast(raw, to: CFAttributedString.self)
            return (attrStr as NSAttributedString).string
        }
        return nil
    }

    public static func string(_ element: AXUIElement, _ attribute: String, maxLength: Int = 500) -> String? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        if let str = raw as? String {
            let trimmed = str.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { return nil }
            if trimmed.count > maxLength {
                return String(trimmed.prefix(maxLength)) + "…"
            }
            return trimmed
        }
        if let num = raw as? NSNumber {
            return num.stringValue
        }
        if CFGetTypeID(raw) == CFAttributedStringGetTypeID() {
            let attrStr = unsafeDowncast(raw, to: CFAttributedString.self)
            let str = (attrStr as NSAttributedString).string.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !str.isEmpty else { return nil }
            return str.count > maxLength ? String(str.prefix(maxLength)) + "…" : str
        }
        return nil
    }

    public static func bool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        guard let raw = copyAttribute(element, attribute) else { return nil }
        if let b = raw as? Bool { return b }
        if let n = raw as? NSNumber { return n.boolValue }
        return nil
    }

    public static func point(_ element: AXUIElement, _ attribute: String = kAXPositionAttribute) -> CGPoint? {
        guard let raw = copyAttribute(element, attribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeDowncast(raw, to: AXValue.self)
        var pt = CGPoint.zero
        guard AXValueGetValue(axVal, .cgPoint, &pt) else { return nil }
        return pt
    }

    public static func size(_ element: AXUIElement, _ attribute: String = kAXSizeAttribute) -> CGSize? {
        guard let raw = copyAttribute(element, attribute),
              CFGetTypeID(raw) == AXValueGetTypeID() else {
            return nil
        }
        let axVal = unsafeDowncast(raw, to: AXValue.self)
        var sz = CGSize.zero
        guard AXValueGetValue(axVal, .cgSize, &sz) else { return nil }
        return sz
    }

    public static func frameScreen(_ element: AXUIElement) -> CGRect? {
        guard let pt = point(element), let sz = size(element) else { return nil }
        return CGRect(origin: pt, size: sz)
    }

    public static func elements(_ element: AXUIElement, _ attribute: String) -> [AXUIElement] {
        guard let raw = copyAttribute(element, attribute),
              let arr = raw as? [AXUIElement] else {
            return []
        }
        for child in arr {
            AXUIElementSetMessagingTimeout(child, messagingTimeoutSeconds)
        }
        return arr
    }

    public static func actions(_ element: AXUIElement) -> [String] {
        var names: CFArray?
        let err = AXUIElementCopyActionNames(element, &names)
        guard err == .success, let list = names as? [String] else { return [] }
        return list
    }

    public static func isAttributeSettable(_ element: AXUIElement, _ attribute: String) -> Bool {
        var settable = DarwinBoolean(false)
        let err = AXUIElementIsAttributeSettable(element, attribute as CFString, &settable)
        return err == .success && settable.boolValue
    }

    /// Resolves the exact `AXUIElement` window corresponding to `windowInfo` using
    /// `_AXUIElementGetWindow` first, then falling back to bounded frame + title similarity
    /// ONLY when `_AXUIElementGetWindow` is unavailable. Never blindly returns an unrelated window.
    public static func findAXWindow(appElement: AXUIElement, matching windowInfo: WindowInfoDTO) -> AXUIElement? {
        let windows = elements(appElement, kAXWindowsAttribute)
        guard !windows.isEmpty else { return nil }

        // 1. Exact CGWindowID match via HIServices `_AXUIElementGetWindow`
        var anyResolvedWindowId = false
        for win in windows {
            if let axWid = SkyLightBridge.shared.windowId(for: win) {
                anyResolvedWindowId = true
                if axWid == windowInfo.window_id {
                    return win
                }
            }
        }

        // If `_AXUIElementGetWindow` worked for this app's windows and none matched `window_id`,
        // do NOT guess a different window (prevents closing/acting on the wrong window!).
        if anyResolvedWindowId {
            return nil
        }

        // 2. Fallback (only when `_AXUIElementGetWindow` is unavailable): strict frame + title match
        let targetBounds = windowInfo.bounds_screen.cgRect
        var bestMatch: AXUIElement?
        var bestScore = Double.greatestFiniteMagnitude
        let maxAcceptableScore = 120.0

        for win in windows {
            let winTitle = string(win, kAXTitleAttribute) ?? ""
            if let rect = frameScreen(win) {
                let dist = hypot(rect.origin.x - targetBounds.origin.x, rect.origin.y - targetBounds.origin.y)
                    + hypot(rect.size.width - targetBounds.size.width, rect.size.height - targetBounds.size.height)
                let titlePenalty = (!windowInfo.title.isEmpty && winTitle == windowInfo.title) ? 0.0 : 25.0
                let score = dist + titlePenalty
                if score < bestScore && score <= maxAcceptableScore {
                    bestScore = score
                    bestMatch = win
                }
            } else if !windowInfo.title.isEmpty && winTitle == windowInfo.title && bestMatch == nil {
                bestMatch = win
            }
        }

        return bestMatch
    }
}
