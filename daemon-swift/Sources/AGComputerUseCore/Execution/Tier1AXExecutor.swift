import ApplicationServices
import CoreGraphics
import Foundation

public struct Tier1AttemptOutcome: Sendable {
    public let succeeded: Bool
    public let elementCenterScreen: CGPoint?
    public let elementRole: String
    public let detail: String
    /// Set when `submit: true` was requested on a value write but `AXConfirm` was unsupported/failed,
    /// signaling `ActionDispatcher` to send a Return key fallback.
    public let needsSubmitKeyFallback: Bool

    public init(
        succeeded: Bool,
        elementCenterScreen: CGPoint?,
        elementRole: String,
        detail: String,
        needsSubmitKeyFallback: Bool = false
    ) {
        self.succeeded = succeeded
        self.elementCenterScreen = elementCenterScreen
        self.elementRole = elementRole
        self.detail = detail
        self.needsSubmitKeyFallback = needsSubmitKeyFallback
    }
}

@AXActor
public enum Tier1AXExecutor {
    private static let maxSafeAppendViaAXValueLength = 100_000

    public static func performElementAction(
        windowId: UInt32,
        refId: String,
        snapshotId: String?,
        action: String,
        value: String?,
        submit: Bool
    ) throws -> Tier1AttemptOutcome {
        guard AXIsProcessTrusted() else {
            throw DaemonRpcError.accessibilityMissing()
        }

        let stored = try SnapshotStore.shared.resolveValidatedElement(
            windowId: windowId,
            refId: refId,
            expectedSnapshotId: snapshotId
        )
        let el = stored.element
        let centerScreen = stored.rectScreenPoints.map { CGPoint(x: $0.midX, y: $0.midY) }

        switch action {
        case "press":
            let err = AXUIElementPerformAction(el, kAXPressAction as CFString)
            if err == .success {
                return Tier1AttemptOutcome(
                    succeeded: true,
                    elementCenterScreen: centerScreen,
                    elementRole: stored.role,
                    detail: "AXPress succeeded on \(stored.role) (\(refId))."
                )
            }
            return Tier1AttemptOutcome(
                succeeded: false,
                elementCenterScreen: centerScreen,
                elementRole: stored.role,
                detail: "AXPress returned AXError(\(err.rawValue))."
            )

        case "confirm":
            let err = AXUIElementPerformAction(el, kAXConfirmAction as CFString)
            if err == .success {
                return Tier1AttemptOutcome(
                    succeeded: true,
                    elementCenterScreen: centerScreen,
                    elementRole: stored.role,
                    detail: "AXConfirm succeeded on \(stored.role) (\(refId))."
                )
            }
            return Tier1AttemptOutcome(
                succeeded: false,
                elementCenterScreen: centerScreen,
                elementRole: stored.role,
                detail: "AXConfirm returned AXError(\(err.rawValue))."
            )

        case "show_menu":
            let err = AXUIElementPerformAction(el, kAXShowMenuAction as CFString)
            return Tier1AttemptOutcome(
                succeeded: err == .success,
                elementCenterScreen: centerScreen,
                elementRole: stored.role,
                detail: err == .success ? "AXShowMenu succeeded." : "AXShowMenu returned AXError(\(err.rawValue))."
            )

        case "increment":
            let err = AXUIElementPerformAction(el, kAXIncrementAction as CFString)
            return Tier1AttemptOutcome(
                succeeded: err == .success,
                elementCenterScreen: centerScreen,
                elementRole: stored.role,
                detail: err == .success ? "AXIncrement succeeded." : "AXIncrement returned AXError(\(err.rawValue))."
            )

        case "decrement":
            let err = AXUIElementPerformAction(el, kAXDecrementAction as CFString)
            return Tier1AttemptOutcome(
                succeeded: err == .success,
                elementCenterScreen: centerScreen,
                elementRole: stored.role,
                detail: err == .success ? "AXDecrement succeeded." : "AXDecrement returned AXError(\(err.rawValue))."
            )

        case "focus":
            let err = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            return Tier1AttemptOutcome(
                succeeded: err == .success,
                elementCenterScreen: centerScreen,
                elementRole: stored.role,
                detail: err == .success ? "Set AXFocused=true." : "Set AXFocused returned AXError(\(err.rawValue))."
            )

        case "set_value":
            guard let textValue = value else {
                throw DaemonRpcError.invalidParams("Parameter 'value' is required when action is 'set_value'.")
            }
            _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            guard AXHelpers.isAttributeSettable(el, kAXValueAttribute) else {
                return Tier1AttemptOutcome(
                    succeeded: false,
                    elementCenterScreen: centerScreen,
                    elementRole: stored.role,
                    detail: "AXValue attribute is not directly settable on \(stored.role); requires keyboard typing fallback."
                )
            }
            let setErr = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, textValue as CFString)
            if setErr != .success {
                return Tier1AttemptOutcome(
                    succeeded: false,
                    elementCenterScreen: centerScreen,
                    elementRole: stored.role,
                    detail: "AXUIElementSetAttributeValue(AXValue) returned AXError(\(setErr.rawValue))."
                )
            }
            var needsSubmitKey = false
            if submit {
                let confirmErr = AXUIElementPerformAction(el, kAXConfirmAction as CFString)
                if confirmErr != .success {
                    needsSubmitKey = true
                }
            }
            let submitNote = submit ? (needsSubmitKey ? " + Return fallback" : " + AXConfirm") : ""
            return Tier1AttemptOutcome(
                succeeded: true,
                elementCenterScreen: centerScreen,
                elementRole: stored.role,
                detail: "Set AXValue (\(textValue.count) chars)\(submitNote) via Tier 1 AX.",
                needsSubmitKeyFallback: needsSubmitKey
            )

        default:
            throw DaemonRpcError.invalidParams("Unsupported act_element action '\(action)'.")
        }
    }

    public static func focusAndOptionallySetElementValue(
        windowId: UInt32,
        refId: String,
        snapshotId: String?,
        text: String,
        clearExisting: Bool,
        submit: Bool
    ) throws -> Tier1AttemptOutcome {
        guard AXIsProcessTrusted() else {
            throw DaemonRpcError.accessibilityMissing()
        }

        let stored = try SnapshotStore.shared.resolveValidatedElement(
            windowId: windowId,
            refId: refId,
            expectedSnapshotId: snapshotId
        )
        let el = stored.element
        let centerScreen = stored.rectScreenPoints.map { CGPoint(x: $0.midX, y: $0.midY) }
        _ = AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue)

        let subrole = AXHelpers.string(el, kAXSubroleAttribute, maxLength: 80)
        let isSecureField = (stored.role == "AXSecureTextField") || (subrole == "AXSecureTextField")

        // Never read-back and rewrite a secure password field when appending
        if AXHelpers.isAttributeSettable(el, kAXValueAttribute) && (!isSecureField || clearExisting) {
            let finalValue: String?
            if clearExisting {
                finalValue = text
            } else {
                // Read RAW untrimmed, untruncated text so whitespace/newlines are preserved and
                // very large documents are NEVER truncated via AXValue overwrite.
                let existing = AXHelpers.rawString(el, kAXValueAttribute) ?? ""
                if existing.count > maxSafeAppendViaAXValueLength {
                    finalValue = nil
                } else {
                    finalValue = existing + text
                }
            }

            if let finalValue {
                let err = AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, finalValue as CFString)
                if err == .success {
                    var needsSubmitKey = false
                    if submit {
                        let confirmErr = AXUIElementPerformAction(el, kAXConfirmAction as CFString)
                        if confirmErr != .success {
                            needsSubmitKey = true
                        }
                    }
                    return Tier1AttemptOutcome(
                        succeeded: true,
                        elementCenterScreen: centerScreen,
                        elementRole: stored.role,
                        detail: "Populated \(stored.role) (\(refId)) directly via AXValue.",
                        needsSubmitKeyFallback: needsSubmitKey
                    )
                }
            }
        }

        return Tier1AttemptOutcome(
            succeeded: false,
            elementCenterScreen: centerScreen,
            elementRole: stored.role,
            detail: "Focused \(refId); delegating text entry to keyboard events."
        )
    }

    public static func raiseWindow(pid: pid_t, windowInfo: WindowInfoDTO) {
        let appEl = AXHelpers.createApplicationElement(pid: pid)
        if let axWin = AXHelpers.findAXWindow(appElement: appEl, matching: windowInfo) {
            _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
        }
    }
}
