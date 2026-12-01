import CoreGraphics
import Foundation

public enum ActionDispatcher {
    public static func actElement(
        windowInfo: WindowInfoDTO,
        refId: String,
        snapshotId: String?,
        action: String,
        value: String?,
        submit: Bool,
        allowForeground: Bool
    ) async throws -> ActionResultDTO {
        // Tier 1: Public Accessibility API
        let tier1 = try await Tier1AXExecutor.performElementAction(
            windowId: windowInfo.window_id,
            refId: refId,
            snapshotId: snapshotId,
            action: action,
            value: value,
            submit: submit
        )

        if tier1.succeeded {
            if tier1.needsSubmitKeyFallback {
                try await sendReturnFallback(windowInfo: windowInfo, allowForeground: allowForeground)
            }
            return ActionResultDTO(
                success: true,
                tierUsed: "tier1_ax",
                action: action,
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                refId: refId,
                pointScreen: tier1.elementCenterScreen.map { PointDTO($0) },
                details: tier1.detail
            )
        }

        // `increment` / `decrement` cannot safely fall back to clicking the control's dead center
        if action == "increment" || action == "decrement" {
            throw DaemonRpcError.internalError(
                "Element '\(refId)' (\(tier1.elementRole)) does not support '\(action)' (\(tier1.detail)). Use bg_click on the specific stepper button or set_value instead."
            )
        }

        guard let centerScreen = tier1.elementCenterScreen else {
            throw DaemonRpcError.foregroundRequired(
                bundleId: windowInfo.bundle_id,
                detail: "\(tier1.detail) Element has no screen bounds for coordinate fallback."
            )
        }

        switch action {
        case "press", "confirm":
            if allowForeground {
                try await Tier3ForegroundInput.clickWithRestore(
                    windowInfo: windowInfo,
                    screenPoint: centerScreen,
                    button: .left,
                    clickCount: 1,
                    modifiers: []
                )
                return ActionResultDTO(
                    success: true,
                    tierUsed: "tier3_foreground",
                    action: action,
                    windowId: windowInfo.window_id,
                    targetBundleId: windowInfo.bundle_id,
                    refId: refId,
                    pointScreen: PointDTO(centerScreen),
                    details: "Tier 1 (\(tier1.detail)) escalated to Tier 3 foreground click with cursor/app restore."
                )
            }
            let tier2Label = try await BackgroundInputActor.shared.click(
                pid: windowInfo.pid,
                windowId: windowInfo.window_id,
                screenPoint: centerScreen,
                button: .left,
                clickCount: 1,
                modifiers: [],
                isTargetFrontmost: windowInfo.is_active_app
            )
            return ActionResultDTO(
                success: true,
                tierUsed: tier2Label,
                action: action,
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                refId: refId,
                pointScreen: PointDTO(centerScreen),
                details: "Tier 1 (\(tier1.detail)) fell back cleanly to \(tier2Label) click at element center."
            )

        case "show_menu":
            if allowForeground {
                try await Tier3ForegroundInput.clickWithRestore(
                    windowInfo: windowInfo,
                    screenPoint: centerScreen,
                    button: .right,
                    clickCount: 1,
                    modifiers: []
                )
                return ActionResultDTO(
                    success: true,
                    tierUsed: "tier3_foreground",
                    action: action,
                    windowId: windowInfo.window_id,
                    targetBundleId: windowInfo.bundle_id,
                    refId: refId,
                    pointScreen: PointDTO(centerScreen),
                    details: "Tier 1 (\(tier1.detail)) escalated to Tier 3 foreground right-click with restore."
                )
            }
            let tier2Label = try await BackgroundInputActor.shared.click(
                pid: windowInfo.pid,
                windowId: windowInfo.window_id,
                screenPoint: centerScreen,
                button: .right,
                clickCount: 1,
                modifiers: [],
                isTargetFrontmost: windowInfo.is_active_app
            )
            return ActionResultDTO(
                success: true,
                tierUsed: tier2Label,
                action: action,
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                refId: refId,
                pointScreen: PointDTO(centerScreen),
                details: "Tier 1 (\(tier1.detail)) fell back cleanly to \(tier2Label) right-click."
            )

        case "focus":
            if allowForeground {
                try await Tier3ForegroundInput.clickWithRestore(
                    windowInfo: windowInfo,
                    screenPoint: centerScreen,
                    button: .left,
                    clickCount: 1,
                    modifiers: []
                )
                return ActionResultDTO(
                    success: true,
                    tierUsed: "tier3_foreground",
                    action: action,
                    windowId: windowInfo.window_id,
                    targetBundleId: windowInfo.bundle_id,
                    refId: refId,
                    pointScreen: PointDTO(centerScreen),
                    details: "Focused element via Tier 3 foreground click with restore."
                )
            }
            let tier2Label = try await BackgroundInputActor.shared.click(
                pid: windowInfo.pid,
                windowId: windowInfo.window_id,
                screenPoint: centerScreen,
                button: .left,
                clickCount: 1,
                modifiers: [],
                isTargetFrontmost: windowInfo.is_active_app
            )
            return ActionResultDTO(
                success: true,
                tierUsed: tier2Label,
                action: action,
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                refId: refId,
                pointScreen: PointDTO(centerScreen),
                details: "Focused element via \(tier2Label) click at center."
            )

        case "set_value":
            guard let textValue = value else {
                throw DaemonRpcError.invalidParams("Parameter 'value' is required for 'set_value'.")
            }
            if allowForeground {
                try await Tier3ForegroundInput.typeUnicodeTextWithRestore(
                    windowInfo: windowInfo,
                    focusClickScreenPoint: centerScreen,
                    text: textValue,
                    clearExisting: true,
                    submit: submit
                )
                return ActionResultDTO(
                    success: true,
                    tierUsed: "tier3_foreground",
                    action: action,
                    windowId: windowInfo.window_id,
                    targetBundleId: windowInfo.bundle_id,
                    refId: refId,
                    pointScreen: PointDTO(centerScreen),
                    details: "Tier 1 (\(tier1.detail)) escalated to Tier 3 foreground Unicode typing (\(textValue.count) chars)."
                )
            }
            let tier2Label = try await BackgroundInputActor.shared.typeUnicodeText(
                pid: windowInfo.pid,
                windowId: windowInfo.window_id,
                focusClickScreenPoint: centerScreen,
                text: textValue,
                clearExisting: true,
                submit: submit,
                isTargetFrontmost: windowInfo.is_active_app
            )
            return ActionResultDTO(
                success: true,
                tierUsed: tier2Label,
                action: action,
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                refId: refId,
                pointScreen: PointDTO(centerScreen),
                details: "Tier 1 (\(tier1.detail)) fell back to \(tier2Label) Unicode typing (\(textValue.count) chars)."
            )

        default:
            throw DaemonRpcError.invalidParams("Unsupported act_element action '\(action)'.")
        }
    }

    public static func bgClick(
        windowInfo: WindowInfoDTO,
        x: Double,
        y: Double,
        coordSpace: CoordinateSpace,
        button: MouseButtonKind,
        clickCount: Int,
        modifiers: CGEventFlags,
        allowForeground: Bool
    ) async throws -> ActionResultDTO {
        let screenPoint = try await resolvePointToScreen(
            windowInfo: windowInfo,
            x: x,
            y: y,
            coordSpace: coordSpace
        )

        if allowForeground {
            try await Tier3ForegroundInput.clickWithRestore(
                windowInfo: windowInfo,
                screenPoint: screenPoint,
                button: button,
                clickCount: clickCount,
                modifiers: modifiers
            )
            return ActionResultDTO(
                success: true,
                tierUsed: "tier3_foreground",
                action: "bg_click",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                pointScreen: PointDTO(screenPoint),
                details: "Clicked (\(button.rawValue), x\(clickCount)) via Tier 3 foreground fallback with cursor/focus restore."
            )
        }

        let tier2Label = try await BackgroundInputActor.shared.click(
            pid: windowInfo.pid,
            windowId: windowInfo.window_id,
            screenPoint: screenPoint,
            button: button,
            clickCount: clickCount,
            modifiers: modifiers,
            isTargetFrontmost: windowInfo.is_active_app
        )
        return ActionResultDTO(
            success: true,
            tierUsed: tier2Label,
            action: "bg_click",
            windowId: windowInfo.window_id,
            targetBundleId: windowInfo.bundle_id,
            pointScreen: PointDTO(screenPoint),
            details: "Clicked (\(button.rawValue), x\(clickCount)) at screen (\(Double(screenPoint.x).clampedInt()), \(Double(screenPoint.y).clampedInt())) from \(coordSpace.rawValue)."
        )
    }

    public static func bgType(
        windowInfo: WindowInfoDTO,
        text: String,
        refId: String?,
        snapshotId: String?,
        clearExisting: Bool,
        submit: Bool,
        allowForeground: Bool
    ) async throws -> ActionResultDTO {
        var focusPoint: CGPoint? = nil

        if let refId, !refId.isEmpty {
            let tier1 = try await Tier1AXExecutor.focusAndOptionallySetElementValue(
                windowId: windowInfo.window_id,
                refId: refId,
                snapshotId: snapshotId,
                text: text,
                clearExisting: clearExisting,
                submit: submit
            )
            if tier1.succeeded {
                if tier1.needsSubmitKeyFallback {
                    try await sendReturnFallback(windowInfo: windowInfo, allowForeground: allowForeground)
                }
                return ActionResultDTO(
                    success: true,
                    tierUsed: "tier1_ax",
                    action: "bg_type",
                    windowId: windowInfo.window_id,
                    targetBundleId: windowInfo.bundle_id,
                    refId: refId,
                    pointScreen: tier1.elementCenterScreen.map { PointDTO($0) },
                    details: tier1.detail
                )
            }
            focusPoint = tier1.elementCenterScreen
        }

        if allowForeground {
            try await Tier3ForegroundInput.typeUnicodeTextWithRestore(
                windowInfo: windowInfo,
                focusClickScreenPoint: focusPoint,
                text: text,
                clearExisting: clearExisting,
                submit: submit
            )
            return ActionResultDTO(
                success: true,
                tierUsed: "tier3_foreground",
                action: "bg_type",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                refId: refId,
                pointScreen: focusPoint.map { PointDTO($0) },
                details: "Typed \(text.count) Unicode characters via Tier 3 foreground fallback with restore."
            )
        }

        let tier2Label = try await BackgroundInputActor.shared.typeUnicodeText(
            pid: windowInfo.pid,
            windowId: windowInfo.window_id,
            focusClickScreenPoint: focusPoint,
            text: text,
            clearExisting: clearExisting,
            submit: submit,
            isTargetFrontmost: windowInfo.is_active_app
        )
        return ActionResultDTO(
            success: true,
            tierUsed: tier2Label,
            action: "bg_type",
            windowId: windowInfo.window_id,
            targetBundleId: windowInfo.bundle_id,
            refId: refId,
            pointScreen: focusPoint.map { PointDTO($0) },
            details: "Typed \(text.count) Unicode characters via \(tier2Label)."
        )
    }

    public static func bgKey(
        windowInfo: WindowInfoDTO,
        key: String,
        modifiers: [String],
        repeatCount: Int,
        allowForeground: Bool
    ) async throws -> ActionResultDTO {
        let keyCode = try await KeyCodeTable.resolveKeyCode(for: key)
        let flags = try KeyCodeTable.parseModifiers(modifiers)

        if allowForeground {
            try await Tier3ForegroundInput.sendKeyWithRestore(
                windowInfo: windowInfo,
                keyCode: keyCode,
                modifiers: flags,
                repeatCount: repeatCount
            )
            return ActionResultDTO(
                success: true,
                tierUsed: "tier3_foreground",
                action: "bg_key",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                details: "Sent key '\(key)' (keyCode=\(keyCode), repeat=\(repeatCount)) via Tier 3 foreground fallback with restore."
            )
        }

        let tier2Label = try await BackgroundInputActor.shared.sendKey(
            pid: windowInfo.pid,
            windowId: windowInfo.window_id,
            keyCode: keyCode,
            modifiers: flags,
            repeatCount: repeatCount,
            isTargetFrontmost: windowInfo.is_active_app
        )
        return ActionResultDTO(
            success: true,
            tierUsed: tier2Label,
            action: "bg_key",
            windowId: windowInfo.window_id,
            targetBundleId: windowInfo.bundle_id,
            details: "Sent key '\(key)' (keyCode=\(keyCode), repeat=\(repeatCount)) via \(tier2Label)."
        )
    }

    public static func bgScroll(
        windowInfo: WindowInfoDTO,
        x: Double,
        y: Double,
        coordSpace: CoordinateSpace,
        deltaX: Double,
        deltaY: Double,
        allowForeground: Bool
    ) async throws -> ActionResultDTO {
        let screenPoint = try await resolvePointToScreen(
            windowInfo: windowInfo,
            x: x,
            y: y,
            coordSpace: coordSpace
        )

        if allowForeground {
            try await Tier3ForegroundInput.scrollWithRestore(
                windowInfo: windowInfo,
                screenPoint: screenPoint,
                deltaX: deltaX,
                deltaY: deltaY
            )
            return ActionResultDTO(
                success: true,
                tierUsed: "tier3_foreground",
                action: "bg_scroll",
                windowId: windowInfo.window_id,
                targetBundleId: windowInfo.bundle_id,
                pointScreen: PointDTO(screenPoint),
                details: "Scrolled (dx=\(deltaX.clampedInt()), dy=\(deltaY.clampedInt())) via Tier 3 foreground fallback with restore."
            )
        }

        let tier2Label = try await BackgroundInputActor.shared.scroll(
            pid: windowInfo.pid,
            windowId: windowInfo.window_id,
            screenPoint: screenPoint,
            deltaX: deltaX,
            deltaY: deltaY,
            isTargetFrontmost: windowInfo.is_active_app
        )
        return ActionResultDTO(
            success: true,
            tierUsed: tier2Label,
            action: "bg_scroll",
            windowId: windowInfo.window_id,
            targetBundleId: windowInfo.bundle_id,
            pointScreen: PointDTO(screenPoint),
            details: "Scrolled (dx=\(deltaX.clampedInt()), dy=\(deltaY.clampedInt())) at screen (\(Double(screenPoint.x).clampedInt()), \(Double(screenPoint.y).clampedInt()))."
        )
    }

    private static func resolvePointToScreen(
        windowInfo: WindowInfoDTO,
        x: Double,
        y: Double,
        coordSpace: CoordinateSpace
    ) async throws -> CGPoint {
        let scale = CoordinateMapper.backingScaleFactor(forWindowBounds: windowInfo.bounds_screen.cgRect)
        let cachedImageSize: IntSizeDTO? = (coordSpace == .imagePx)
            ? await SnapshotStore.shared.latestImageSizePx(for: windowInfo.window_id)
            : nil
        let mapper = CoordinateMapper(
            windowBoundsScreen: windowInfo.bounds_screen.cgRect,
            displayBackingScale: scale,
            actualImageSizePx: cachedImageSize
        )
        let (_, screenPoint) = try mapper.resolveValidatedTargetPoint(
            CGPoint(x: x, y: y),
            in: coordSpace
        )
        return screenPoint
    }

    private static func sendReturnFallback(
        windowInfo: WindowInfoDTO,
        allowForeground: Bool
    ) async throws {
        if allowForeground {
            try await Tier3ForegroundInput.sendKeyWithRestore(
                windowInfo: windowInfo,
                keyCode: 36,
                modifiers: [],
                repeatCount: 1
            )
        } else {
            _ = try await BackgroundInputActor.shared.sendKey(
                pid: windowInfo.pid,
                windowId: windowInfo.window_id,
                keyCode: 36,
                modifiers: [],
                repeatCount: 1,
                isTargetFrontmost: windowInfo.is_active_app
            )
        }
    }
}
