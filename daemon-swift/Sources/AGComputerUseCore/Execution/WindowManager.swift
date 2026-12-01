import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

@AXActor
public enum WindowManager {
    private static let minCoord: Double = -50_000.0
    private static let maxCoord: Double = 50_000.0
    private static let minWidth: Double = 100.0
    private static let minHeight: Double = 80.0
    private static let maxDimension: Double = 20_000.0

    public static func manageWindow(
        windowInfo: WindowInfoDTO,
        operation: String,
        x: Double?,
        y: Double?,
        width: Double?,
        height: Double?,
        allowForeground: Bool
    ) async throws -> ActionResultDTO {
        guard AXIsProcessTrusted() else {
            throw DaemonRpcError.accessibilityMissing()
        }

        let appEl = AXHelpers.createApplicationElement(pid: windowInfo.pid)
        guard let axWin = AXHelpers.findAXWindow(appElement: appEl, matching: windowInfo) else {
            throw DaemonRpcError.windowNotFound(windowInfo.window_id)
        }

        switch operation {
        case "move":
            guard let x, let y else {
                throw DaemonRpcError.invalidParams("Parameters 'x' and 'y' are required for operation 'move'.")
            }
            try validatePoint(x: x, y: y)
            try setPosition(axWin, CGPoint(x: x, y: y))
            return ActionResultDTO(
                success: true,
                tierUsed: "tier1_ax",
                action: "manage_window:move",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                pointScreen: PointDTO(x: x, y: y),
                details: "Moved window to (\(x.clampedInt()), \(y.clampedInt()))."
            )

        case "resize":
            guard let width, let height else {
                throw DaemonRpcError.invalidParams("Parameters 'width' and 'height' are required for operation 'resize'.")
            }
            try validateSize(width: width, height: height)
            try setSize(axWin, CGSize(width: width, height: height))
            return ActionResultDTO(
                success: true,
                tierUsed: "tier1_ax",
                action: "manage_window:resize",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                details: "Resized window to \(width.clampedInt())x\(height.clampedInt())."
            )

        case "set_bounds":
            guard let x, let y, let width, let height else {
                throw DaemonRpcError.invalidParams("Parameters 'x', 'y', 'width', and 'height' are required for 'set_bounds'.")
            }
            try validatePoint(x: x, y: y)
            try validateSize(width: width, height: height)
            try setPosition(axWin, CGPoint(x: x, y: y))
            try setSize(axWin, CGSize(width: width, height: height))
            return ActionResultDTO(
                success: true,
                tierUsed: "tier1_ax",
                action: "manage_window:set_bounds",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                pointScreen: PointDTO(x: x, y: y),
                details: "Updated window bounds to (\(x.clampedInt()), \(y.clampedInt()), \(width.clampedInt())x\(height.clampedInt()))."
            )

        case "minimize":
            let err = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanTrue)
            guard err == .success else {
                throw DaemonRpcError.internalError("Failed to minimize window (AXError \(err.rawValue)).")
            }
            return ActionResultDTO(
                success: true,
                tierUsed: "tier1_ax",
                action: "manage_window:minimize",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                details: "Window minimized."
            )

        case "unminimize":
            let err = AXUIElementSetAttributeValue(axWin, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            guard err == .success else {
                throw DaemonRpcError.internalError("Failed to unminimize window (AXError \(err.rawValue)).")
            }
            return ActionResultDTO(
                success: true,
                tierUsed: "tier1_ax",
                action: "manage_window:unminimize",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                details: "Window restored from Dock without stealing focus."
            )

        case "close":
            guard let closeBtnRaw = AXHelpers.copyAttribute(axWin, kAXCloseButtonAttribute),
                  CFGetTypeID(closeBtnRaw) == AXUIElementGetTypeID() else {
                throw DaemonRpcError.internalError("Window does not expose a valid AXCloseButton.")
            }
            let closeBtn = unsafeDowncast(closeBtnRaw, to: AXUIElement.self)
            let err = AXUIElementPerformAction(closeBtn, kAXPressAction as CFString)
            guard err == .success else {
                throw DaemonRpcError.internalError("Pressing AXCloseButton failed (AXError \(err.rawValue)).")
            }
            return ActionResultDTO(
                success: true,
                tierUsed: "tier1_ax",
                action: "manage_window:close",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                details: "Pressed window close button."
            )

        case "activate":
            guard allowForeground else {
                throw DaemonRpcError.foregroundRequired(
                    bundleId: windowInfo.bundle_id,
                    detail: "Operation 'activate' brings the target window to the foreground and requires allow_foreground: true."
                )
            }
            _ = AXUIElementPerformAction(axWin, kAXRaiseAction as CFString)
            await MainActor.run {
                if let targetApp = NSRunningApplication(processIdentifier: windowInfo.pid) {
                    NSApp.yieldActivation(to: targetApp)
                    _ = targetApp.activate()
                }
            }
            return ActionResultDTO(
                success: true,
                tierUsed: "tier3_foreground",
                action: "manage_window:activate",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                details: "Activated and raised window in foreground."
            )

        default:
            throw DaemonRpcError.invalidParams("Unsupported manage_window operation '\(operation)'.")
        }
    }

    private static func validatePoint(x: Double, y: Double) throws {
        guard x.isFinite, y.isFinite,
              x >= minCoord, x <= maxCoord,
              y >= minCoord, y <= maxCoord else {
            throw DaemonRpcError.invalidParams(
                "Window coordinates (x, y) must be finite numbers between \(Int(minCoord)) and \(Int(maxCoord))."
            )
        }
    }

    private static func validateSize(width: Double, height: Double) throws {
        guard width.isFinite, height.isFinite,
              width >= minWidth, width <= maxDimension,
              height >= minHeight, height <= maxDimension else {
            throw DaemonRpcError.invalidParams(
                "Window size must be within width \(Int(minWidth))...\(Int(maxDimension)) and height \(Int(minHeight))...\(Int(maxDimension))."
            )
        }
    }

    private static func setPosition(_ axWin: AXUIElement, _ pt: CGPoint) throws {
        var mutablePt = pt
        guard let axVal = AXValueCreate(.cgPoint, &mutablePt) else {
            throw DaemonRpcError.internalError("Failed to encode CGPoint AXValue.")
        }
        let err = AXUIElementSetAttributeValue(axWin, kAXPositionAttribute as CFString, axVal)
        guard err == .success else {
            throw DaemonRpcError.internalError("Window position is not movable (AXError \(err.rawValue)).")
        }
    }

    private static func setSize(_ axWin: AXUIElement, _ sz: CGSize) throws {
        var mutableSz = sz
        guard let axVal = AXValueCreate(.cgSize, &mutableSz) else {
            throw DaemonRpcError.internalError("Failed to encode CGSize AXValue.")
        }
        let err = AXUIElementSetAttributeValue(axWin, kAXSizeAttribute as CFString, axVal)
        guard err == .success else {
            throw DaemonRpcError.internalError("Window size is not resizable (AXError \(err.rawValue)).")
        }
    }
}
