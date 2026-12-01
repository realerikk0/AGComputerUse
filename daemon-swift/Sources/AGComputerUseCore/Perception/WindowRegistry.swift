import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

public struct RunningAppSnapshot: Sendable {
    public let pid: pid_t
    public let bundleId: String
    public let appName: String
    public let isActive: Bool
    public let isProhibitedHelper: Bool
    public let bundlePath: String?
    public let isElectronOrChromium: Bool
}

public enum WindowRegistry {
    @MainActor
    public static func snapshotRunningApps() -> [pid_t: RunningAppSnapshot] {
        var map: [pid_t: RunningAppSnapshot] = [:]
        for app in NSWorkspace.shared.runningApplications {
            let pid = app.processIdentifier
            guard pid > 0 else { continue }
            let bundleId = app.bundleIdentifier ?? ""
            let name = app.localizedName ?? (bundleId.isEmpty ? "PID \(pid)" : bundleId)
            let bundlePath = app.bundleURL?.path
            let isElectron = Self.detectElectronOrChromium(bundleId: bundleId, bundlePath: bundlePath)
            let isProhibited = (app.activationPolicy == .prohibited)
                || bundleId.lowercased().contains(".xpc.")
            map[pid] = RunningAppSnapshot(
                pid: pid,
                bundleId: bundleId,
                appName: name,
                isActive: app.isActive,
                isProhibitedHelper: isProhibited,
                bundlePath: bundlePath,
                isElectronOrChromium: isElectron
            )
        }
        return map
    }

    public static func detectElectronOrChromium(bundleId: String, bundlePath: String?) -> Bool {
        let lowerId = bundleId.lowercased()
        let knownPrefixes = [
            "com.google.chrome",
            "org.chromium.",
            "com.brave.browser",
            "com.microsoft.edgemac",
            "company.thebrowser.browser",
            "com.microsoft.vscode",
            "com.todesktop.",
            "com.tinyspeck.slackmacgap",
            "notion.id",
            "com.linear",
            "md.obsidian",
            "com.electron."
        ]
        if knownPrefixes.contains(where: { lowerId.hasPrefix($0) }) {
            return true
        }
        if let bundlePath {
            let electronFramework = (bundlePath as NSString)
                .appendingPathComponent("Contents/Frameworks/Electron Framework.framework")
            if FileManager.default.fileExists(atPath: electronFramework) {
                return true
            }
        }
        return false
    }

    public static func listWindows(
        appFilter: String? = nil,
        includeMinimized: Bool = true,
        includeUtility: Bool = false,
        policyEngine: PolicyEngine
    ) async -> [WindowInfoDTO] {
        let appMap = await snapshotRunningApps()
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return []
        }

        let normalizedFilter = appFilter?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var results: [WindowInfoDTO] = []
        var seenWindowIds = Set<UInt32>()

        for entry in rawList {
            guard let widNum = entry[kCGWindowNumber as String] as? NSNumber else { continue }
            let wid = widNum.uint32Value
            guard wid != 0, !seenWindowIds.contains(wid) else { continue }

            let ownerPid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            guard ownerPid > 0 else { continue }

            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            if !includeUtility && layer != 0 {
                continue
            }

            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            if !includeUtility && alpha <= 0.01 {
                continue
            }

            var bounds = CGRect.zero
            if let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
               let parsed = CGRect(dictionaryRepresentation: boundsDict) {
                bounds = parsed
            }
            let minDim: CGFloat = includeUtility ? 8.0 : 40.0
            if bounds.width < minDim || bounds.height < minDim {
                continue
            }

            let appSnap = appMap[ownerPid]
            if !includeUtility && (appSnap?.isProhibitedHelper == true) {
                continue
            }
            let bundleId = appSnap?.bundleId ?? ""
            let cgOwnerName = entry[kCGWindowOwnerName as String] as? String
            let ownerName = appSnap?.appName ?? cgOwnerName ?? "PID \(ownerPid)"

            // Never expose hardcoded OS security / self-protection windows in list_windows
            if await policyEngine.isHardcodedSystemDeny(bundleId: bundleId, ownerName: cgOwnerName ?? ownerName) {
                continue
            }

            if let filter = normalizedFilter, !filter.isEmpty {
                let matchesBundle = bundleId.lowercased().contains(filter)
                let matchesName = ownerName.lowercased().contains(filter)
                if !matchesBundle && !matchesName {
                    continue
                }
            }

            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            let isMinimized = !isOnScreen && layer == 0
            let tier = await policyEngine.classify(bundleId: bundleId, ownerName: cgOwnerName ?? ownerName)
            // Never leak window titles of deny-tier apps (e.g., password manager vault names)
            let rawTitle = (tier == .deny) ? "" : ((entry[kCGWindowName as String] as? String) ?? "")

            seenWindowIds.insert(wid)
            results.append(
                WindowInfoDTO(
                    windowId: wid,
                    pid: ownerPid,
                    bundleId: bundleId,
                    appName: ownerName,
                    title: rawTitle,
                    boundsScreen: RectDTO(bounds),
                    layer: layer,
                    alpha: alpha,
                    isMinimized: isMinimized,
                    isOnScreen: isOnScreen,
                    isActiveApp: appSnap?.isActive ?? false,
                    policyTier: tier
                )
            )
        }

        // Enrich empty window titles and real AXMinimized status BEFORE filtering minimized windows,
        // so windows on other Spaces aren't falsely discarded; skip deny-tier apps completely!
        if AXIsProcessTrusted() {
            results = await enrichWindowMetadataViaAX(windows: results)
        }

        if !includeMinimized {
            results = results.filter { !$0.is_minimized }
        }

        return results
    }

    public static func resolveWindow(
        windowId: UInt32,
        policyEngine: PolicyEngine
    ) async -> (window: WindowInfoDTO, appSnapshot: RunningAppSnapshot?)? {
        let appMap = await snapshotRunningApps()
        guard let rawList = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return nil
        }

        for entry in rawList {
            guard let wid = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  wid == windowId else {
                continue
            }
            let ownerPid = (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value ?? 0
            let layer = (entry[kCGWindowLayer as String] as? NSNumber)?.intValue ?? 0
            let alpha = (entry[kCGWindowAlpha as String] as? NSNumber)?.doubleValue ?? 1.0
            var bounds = CGRect.zero
            if let boundsDict = entry[kCGWindowBounds as String] as? NSDictionary,
               let parsed = CGRect(dictionaryRepresentation: boundsDict) {
                bounds = parsed
            }
            let appSnap = appMap[ownerPid]
            let bundleId = appSnap?.bundleId ?? ""
            let cgOwnerName = entry[kCGWindowOwnerName as String] as? String
            let ownerName = appSnap?.appName ?? cgOwnerName ?? "PID \(ownerPid)"
            let isOnScreen = (entry[kCGWindowIsOnscreen as String] as? NSNumber)?.boolValue ?? false
            let tier = await policyEngine.classify(bundleId: bundleId, ownerName: cgOwnerName ?? ownerName)
            let title = (tier == .deny) ? "" : ((entry[kCGWindowName as String] as? String) ?? "")
            let isMinimized = !isOnScreen && layer == 0

            var info = WindowInfoDTO(
                windowId: wid,
                pid: ownerPid,
                bundleId: bundleId,
                appName: ownerName,
                title: title,
                boundsScreen: RectDTO(bounds),
                layer: layer,
                alpha: alpha,
                isMinimized: isMinimized,
                isOnScreen: isOnScreen,
                isActiveApp: appSnap?.isActive ?? false,
                policyTier: tier
            )

            // Never touch Accessibility IPC on deny-tier applications!
            if tier != .deny && AXIsProcessTrusted() && (title.isEmpty || !isOnScreen) {
                info = await enrichSingleWindowViaAX(window: info)
            }

            return (info, appSnap)
        }
        return nil
    }

    @AXActor
    private static func enrichWindowMetadataViaAX(windows: [WindowInfoDTO]) -> [WindowInfoDTO] {
        var appElements: [pid_t: AXUIElement] = [:]
        return windows.map { win in
            // Strictly skip deny-tier apps so we never send AX IPC to password managers / OS security dialogs
            guard win.policy_tier != .deny else { return win }
            guard win.title.isEmpty || !win.is_on_screen else { return win }
            let appEl = appElements[win.pid] ?? {
                let created = AXHelpers.createApplicationElement(pid: win.pid)
                appElements[win.pid] = created
                return created
            }()
            guard let axWin = AXHelpers.findAXWindow(appElement: appEl, matching: win) else {
                return win
            }
            let axTitle = win.title.isEmpty ? (AXHelpers.string(axWin, kAXTitleAttribute) ?? "") : win.title
            let axMin = AXHelpers.bool(axWin, kAXMinimizedAttribute) ?? win.is_minimized
            return WindowInfoDTO(
                windowId: win.window_id,
                pid: win.pid,
                bundleId: win.bundle_id,
                appName: win.app_name,
                title: axTitle,
                boundsScreen: win.bounds_screen,
                layer: win.layer,
                alpha: win.alpha,
                isMinimized: axMin,
                isOnScreen: win.is_on_screen,
                isActiveApp: win.is_active_app,
                policyTier: win.policy_tier
            )
        }
    }

    @AXActor
    private static func enrichSingleWindowViaAX(window win: WindowInfoDTO) -> WindowInfoDTO {
        guard win.policy_tier != .deny else { return win }
        let appEl = AXHelpers.createApplicationElement(pid: win.pid)
        guard let axWin = AXHelpers.findAXWindow(appElement: appEl, matching: win) else {
            return win
        }
        let axTitle = win.title.isEmpty ? (AXHelpers.string(axWin, kAXTitleAttribute) ?? "") : win.title
        let axMin = AXHelpers.bool(axWin, kAXMinimizedAttribute) ?? win.is_minimized
        return WindowInfoDTO(
            windowId: win.window_id,
            pid: win.pid,
            bundleId: win.bundle_id,
            appName: win.app_name,
            title: axTitle,
            boundsScreen: win.bounds_screen,
            layer: win.layer,
            alpha: win.alpha,
            isMinimized: axMin,
            isOnScreen: win.is_on_screen,
            isActiveApp: win.is_active_app,
            policyTier: win.policy_tier
        )
    }
}
