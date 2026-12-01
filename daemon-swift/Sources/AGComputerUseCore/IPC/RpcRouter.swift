import ApplicationServices
import CoreGraphics
import Foundation

public actor RpcRouter {
    private let paths: RuntimePaths
    private let policyEngine: PolicyEngine
    private let peerVerifier: PeerVerifier
    private let startedAt: Date
    private let onStatusChange: (@Sendable (String?, Bool) -> Void)?

    public init(
        paths: RuntimePaths,
        policyEngine: PolicyEngine,
        peerVerifier: PeerVerifier = PeerVerifier(),
        startedAt: Date = Date(),
        onStatusChange: (@Sendable (String?, Bool) -> Void)? = nil
    ) {
        self.paths = paths
        self.policyEngine = policyEngine
        self.peerVerifier = peerVerifier
        self.startedAt = startedAt
        self.onStatusChange = onStatusChange
    }

    public func handleRawLine(
        _ lineData: Data,
        peerPid: pid_t,
        isClientConnected: @escaping @Sendable () -> Bool = { true }
    ) async -> JsonRpcResponse? {
        let decoder = JSONDecoder()
        let req: JsonRpcRequest
        do {
            req = try decoder.decode(JsonRpcRequest.self, from: lineData)
        } catch {
            return .failure(id: .null, error: DaemonRpcError.parseError("Invalid JSON-RPC payload: \(error.localizedDescription)").rpcError)
        }

        guard req.jsonrpc == "2.0" else {
            return .failure(
                id: req.id ?? .null,
                error: DaemonRpcError.invalidRequest("Field 'jsonrpc' must be '2.0'.").rpcError
            )
        }

        // JSON-RPC notifications (omitted id) execute without sending a response frame
        let responseId = req.id

        do {
            let resultValue = try await dispatch(
                method: req.method,
                params: req.params,
                peerPid: peerPid,
                isClientConnected: isClientConnected
            )
            guard let responseId else { return nil }
            return .success(id: responseId, result: resultValue)
        } catch let daemonErr as DaemonRpcError {
            guard let responseId else { return nil }
            return .failure(id: responseId, error: daemonErr.rpcError)
        } catch {
            guard let responseId else { return nil }
            return .failure(
                id: responseId,
                error: DaemonRpcError.internalError(error.localizedDescription).rpcError
            )
        }
    }

    private func dispatch(
        method: String,
        params: JSONValue?,
        peerPid: pid_t,
        isClientConnected: @escaping @Sendable () -> Bool
    ) async throws -> JSONValue {
        switch method {
        case "ping":
            return .object(["pong": .bool(true), "pid": .int(Int64(ProcessInfo.processInfo.processIdentifier))])

        case "health_check":
            if params?.bool("prompt_permissions") == true {
                let opts: [String: Bool] = ["AXTrustedCheckOptionPrompt": true]
                _ = AXIsProcessTrustedWithOptions(opts as CFDictionary)
                if !CGPreflightScreenCaptureAccess() {
                    _ = CGRequestScreenCaptureAccess()
                }
            }
            let paused = await AutomationControlState.shared.isPaused()
            let osVer = ProcessInfo.processInfo.operatingSystemVersionString
            let bundlePath = Bundle.main.bundlePath
            let bundleId = Bundle.main.bundleIdentifier ?? DaemonConstants.bundleIdentifier
            let health = HealthCheckDTO(
                daemonPid: ProcessInfo.processInfo.processIdentifier,
                daemonVersion: DaemonConstants.version,
                macosVersion: osVer,
                uptimeSeconds: Date().timeIntervalSince(startedAt),
                bundleId: bundleId,
                bundlePath: bundlePath,
                socketPath: paths.socketPath,
                paused: paused,
                permissions: PermissionsStatusDTO(
                    accessibility: AXIsProcessTrusted(),
                    screenRecording: CGPreflightScreenCaptureAccess()
                ),
                skylight: SkyLightBridge.shared.capabilities,
                policy: await policyEngine.summary()
            )
            return try .fromEncodable(health)

        case "resolve_window":
            guard let windowId = params?.uint32("window_id") else {
                throw DaemonRpcError.invalidParams("Missing required integer parameter 'window_id'.")
            }
            guard let resolved = await WindowRegistry.resolveWindow(windowId: windowId, policyEngine: policyEngine) else {
                throw DaemonRpcError.windowNotFound(windowId)
            }
            // If called by a verified Antigravity PreToolUse hook (`pre-tool-guard.mjs`),
            // record a short-lived attestation ticket bound to `(window_id, tool_name, allow_foreground)`.
            if let hookMeta = params?.objectValue?["pretool_hook"],
               let hookTool = hookMeta.string("tool_name"), !hookTool.isEmpty {
                let peerInfo = PeerVerifier.inspectPeer(pid: peerPid)
                if peerInfo.isAntigravityHookLineage {
                    let allowFg = hookMeta.bool("allow_foreground") ?? false
                    await peerVerifier.recordPreToolGate(
                        windowId: windowId,
                        toolName: hookTool,
                        allowForeground: allowFg
                    )
                }
            }
            return try .fromEncodable(resolved.window)

        case "list_windows":
            let appFilter = params?.string("app")
            let includeMinimized = params?.bool("include_minimized") ?? true
            let includeUtility = params?.bool("include_utility") ?? false
            let windows = await WindowRegistry.listWindows(
                appFilter: appFilter,
                includeMinimized: includeMinimized,
                includeUtility: includeUtility,
                policyEngine: policyEngine
            )
            return try .fromEncodable(windows)

        case "get_window_state":
            guard let windowId = params?.uint32("window_id") else {
                throw DaemonRpcError.invalidParams("Missing required integer parameter 'window_id'.")
            }
            guard let resolved = await WindowRegistry.resolveWindow(windowId: windowId, policyEngine: policyEngine) else {
                throw DaemonRpcError.windowNotFound(windowId)
            }
            let win = resolved.window
            try await enforceReadPolicy(window: win)

            let modeStr = params?.string("screenshot_mode") ?? "none"
            guard let screenshotMode = ScreenshotMode(rawValue: modeStr) else {
                throw DaemonRpcError.invalidParams("Invalid screenshot_mode '\(modeStr)'. Expected 'none', 'inline', or 'file'.")
            }
            let maxNodes = params?.int("max_nodes") ?? 250
            let filterRole = params?.string("filter_role")

            let backingScale = CoordinateMapper.backingScaleFactor(forWindowBounds: win.bounds_screen.cgRect)
            let initialMapper = CoordinateMapper(
                windowBoundsScreen: win.bounds_screen.cgRect,
                displayBackingScale: backingScale
            )

            let isElectron = resolved.appSnapshot?.isElectronOrChromium ?? false
            let extraction = try await AXTreeExtractor.shared.extractWindowTree(
                windowInfo: win,
                isElectronOrChromium: isElectron,
                mapper: initialMapper,
                maxNodes: maxNodes,
                filterRole: filterRole
            )

            let (screenshotDTO, actualImgSize) = try await WindowCapturer.shared.captureWindow(
                windowInfo: win,
                snapshotId: extraction.snapshotId,
                mode: screenshotMode,
                backingScale: backingScale,
                cacheDir: paths.screenshotCacheDir
            )

            await SnapshotStore.shared.updateImageSizePx(
                windowId: win.window_id,
                snapshotId: extraction.snapshotId,
                imageSizePx: actualImgSize
            )

            let finalMapper = CoordinateMapper(
                windowBoundsScreen: win.bounds_screen.cgRect,
                displayBackingScale: backingScale,
                actualImageSizePx: actualImgSize
            )

            let stateDTO = WindowStateDTO(
                snapshotId: extraction.snapshotId,
                capturedAt: ISO8601DateFormatter().string(from: Date()),
                window: win,
                coordinateSpace: finalMapper.transformDTO,
                tree: extraction.tree,
                interactiveRefCount: extraction.interactiveRefCount,
                totalEmittedNodes: extraction.totalEmittedNodes,
                truncated: extraction.truncated,
                electronAccessibilityActivated: extraction.electronActivated,
                screenshot: screenshotDTO
            )
            return try .fromEncodable(stateDTO)

        case "act_element":
            let win = try await requireMutatingTargetWindow(
                params: params,
                method: method,
                peerPid: peerPid,
                isClientConnected: isClientConnected
            )
            // Support both `ref_id` and `element_id` seamlessly
            guard let refId = params?.string("ref_id") ?? params?.string("element_id"), !refId.isEmpty else {
                throw DaemonRpcError.invalidParams("Missing required string parameter 'ref_id' (or 'element_id').")
            }
            guard let action = params?.string("action"), !action.isEmpty else {
                throw DaemonRpcError.invalidParams("Missing required string parameter 'action'.")
            }
            let snapshotId = params?.string("snapshot_id")
            let value = params?.string("value")
            let submit = params?.bool("submit") ?? false
            let allowForeground = params?.bool("allow_foreground") ?? false

            return try await withTargetIndicator(appName: win.app_name) {
                let res = try await ActionDispatcher.actElement(
                    windowInfo: win,
                    refId: refId,
                    snapshotId: snapshotId,
                    action: action,
                    value: value,
                    submit: submit,
                    allowForeground: allowForeground
                )
                return try .fromEncodable(res)
            }

        case "bg_click":
            let win = try await requireMutatingTargetWindow(
                params: params,
                method: method,
                peerPid: peerPid,
                isClientConnected: isClientConnected
            )
            guard let x = params?.double("x"), let y = params?.double("y") else {
                throw DaemonRpcError.invalidParams("Parameters 'x' and 'y' are required for bg_click.")
            }
            let spaceStr = params?.string("coord_space") ?? "window_points"
            guard let space = CoordinateSpace(rawValue: spaceStr) else {
                throw DaemonRpcError.invalidParams("Invalid coord_space '\(spaceStr)'.")
            }
            let buttonStr = params?.string("button") ?? "left"
            guard let button = MouseButtonKind(rawValue: buttonStr) else {
                throw DaemonRpcError.invalidParams("Invalid mouse button '\(buttonStr)'.")
            }
            let clickCount = params?.int("click_count") ?? 1
            let modifierNames = params?.stringArray("modifiers") ?? []
            let flags = try KeyCodeTable.parseModifiers(modifierNames)
            let allowForeground = params?.bool("allow_foreground") ?? false

            return try await withTargetIndicator(appName: win.app_name) {
                let res = try await ActionDispatcher.bgClick(
                    windowInfo: win,
                    x: x,
                    y: y,
                    coordSpace: space,
                    button: button,
                    clickCount: clickCount,
                    modifiers: flags,
                    allowForeground: allowForeground
                )
                return try .fromEncodable(res)
            }

        case "bg_type":
            let win = try await requireMutatingTargetWindow(
                params: params,
                method: method,
                peerPid: peerPid,
                isClientConnected: isClientConnected
            )
            guard let text = params?.string("text"), !text.isEmpty else {
                throw DaemonRpcError.invalidParams("Non-empty string parameter 'text' is required for bg_type.")
            }
            let refId = params?.string("ref_id") ?? params?.string("element_id")
            let snapshotId = params?.string("snapshot_id")
            let clearExisting = params?.bool("clear_existing") ?? false
            let submit = params?.bool("submit") ?? false
            let allowForeground = params?.bool("allow_foreground") ?? false

            return try await withTargetIndicator(appName: win.app_name) {
                let res = try await ActionDispatcher.bgType(
                    windowInfo: win,
                    text: text,
                    refId: refId,
                    snapshotId: snapshotId,
                    clearExisting: clearExisting,
                    submit: submit,
                    allowForeground: allowForeground
                )
                return try .fromEncodable(res)
            }

        case "bg_key":
            let win = try await requireMutatingTargetWindow(
                params: params,
                method: method,
                peerPid: peerPid,
                isClientConnected: isClientConnected
            )
            guard let key = params?.string("key"), !key.isEmpty else {
                throw DaemonRpcError.invalidParams("Parameter 'key' is required for bg_key.")
            }
            let modifiers = params?.stringArray("modifiers") ?? []
            let repeatCount = params?.int("repeat") ?? 1
            let allowForeground = params?.bool("allow_foreground") ?? false

            return try await withTargetIndicator(appName: win.app_name) {
                let res = try await ActionDispatcher.bgKey(
                    windowInfo: win,
                    key: key,
                    modifiers: modifiers,
                    repeatCount: repeatCount,
                    allowForeground: allowForeground
                )
                return try .fromEncodable(res)
            }

        case "bg_scroll":
            let win = try await requireMutatingTargetWindow(
                params: params,
                method: method,
                peerPid: peerPid,
                isClientConnected: isClientConnected
            )
            guard let x = params?.double("x"),
                  let y = params?.double("y"),
                  let deltaY = params?.double("delta_y") else {
                throw DaemonRpcError.invalidParams("Parameters 'x', 'y', and 'delta_y' are required for bg_scroll.")
            }
            let deltaX = params?.double("delta_x") ?? 0.0
            let spaceStr = params?.string("coord_space") ?? "window_points"
            guard let space = CoordinateSpace(rawValue: spaceStr) else {
                throw DaemonRpcError.invalidParams("Invalid coord_space '\(spaceStr)'.")
            }
            let allowForeground = params?.bool("allow_foreground") ?? false

            return try await withTargetIndicator(appName: win.app_name) {
                let res = try await ActionDispatcher.bgScroll(
                    windowInfo: win,
                    x: x,
                    y: y,
                    coordSpace: space,
                    deltaX: deltaX,
                    deltaY: deltaY,
                    allowForeground: allowForeground
                )
                return try .fromEncodable(res)
            }

        case "manage_window":
            let win = try await requireMutatingTargetWindow(
                params: params,
                method: method,
                peerPid: peerPid,
                isClientConnected: isClientConnected
            )
            guard let operation = params?.string("operation"), !operation.isEmpty else {
                throw DaemonRpcError.invalidParams("Parameter 'operation' is required for manage_window.")
            }
            let allowForeground = params?.bool("allow_foreground") ?? false

            return try await withTargetIndicator(appName: win.app_name) {
                let res = try await WindowManager.manageWindow(
                    windowInfo: win,
                    operation: operation,
                    x: params?.double("x"),
                    y: params?.double("y"),
                    width: params?.double("width"),
                    height: params?.double("height"),
                    allowForeground: allowForeground
                )
                return try .fromEncodable(res)
            }

        default:
            throw DaemonRpcError.methodNotFound(method)
        }
    }

    private func enforceReadPolicy(window: WindowInfoDTO) async throws {
        let tier = await policyEngine.classify(bundleId: window.bundle_id, ownerName: window.app_name)
        if tier == .deny {
            throw DaemonRpcError.policyDenied(
                bundleId: window.bundle_id,
                tier: .deny,
                message: "Policy denies inspecting application '\(window.app_name)' (\(window.bundle_id))."
            )
        }
    }

    private func requireMutatingTargetWindow(
        params: JSONValue?,
        method: String,
        peerPid: pid_t,
        isClientConnected: @escaping @Sendable () -> Bool
    ) async throws -> WindowInfoDTO {
        if await AutomationControlState.shared.isPaused() {
            throw DaemonRpcError.automationPaused()
        }

        guard let windowId = params?.uint32("window_id") else {
            throw DaemonRpcError.invalidParams("Missing required integer parameter 'window_id'.")
        }
        guard let resolved = await WindowRegistry.resolveWindow(windowId: windowId, policyEngine: policyEngine) else {
            throw DaemonRpcError.windowNotFound(windowId)
        }

        let win = resolved.window
        let allowForeground = params?.bool("allow_foreground") ?? false
        let baseTier = await policyEngine.classify(bundleId: win.bundle_id, ownerName: win.app_name)

        switch baseTier {
        case .deny:
            throw DaemonRpcError.policyDenied(
                bundleId: win.bundle_id,
                tier: .deny,
                message: "Policy denies mutating actions on '\(win.app_name)' (\(win.bundle_id))."
            )

        case .viewOnly:
            throw DaemonRpcError.policyDenied(
                bundleId: win.bundle_id,
                tier: .viewOnly,
                message: "Application '\(win.app_name)' (\(win.bundle_id)) is classified as view_only."
            )

        case .allow:
            if allowForeground {
                let needsAsk = await policyEngine.requiresAskForForeground()
                if needsAsk {
                    try await verifyOrPromptAskApproval(
                        window: win,
                        method: method,
                        allowForeground: true,
                        params: params,
                        peerPid: peerPid,
                        isClientConnected: isClientConnected
                    )
                }
            }

        case .ask:
            try await verifyOrPromptAskApproval(
                window: win,
                method: method,
                allowForeground: allowForeground,
                params: params,
                peerPid: peerPid,
                isClientConnected: isClientConnected
            )
        }

        return win
    }

    private func verifyOrPromptAskApproval(
        window: WindowInfoDTO,
        method: String,
        allowForeground: Bool,
        params: JSONValue?,
        peerPid: pid_t,
        isClientConnected: @escaping @Sendable () -> Bool
    ) async throws {
        // 1. Check if this client is a verified Antigravity MCP server AND a verified PreToolUse hook
        //    actually ran for this `(window_id, method, allowForeground)` call recently.
        let peerInfo = PeerVerifier.inspectPeer(pid: peerPid)
        let preToolUseGated: Bool = {
            guard let callerCtx = params?.objectValue?["caller_context"] else { return false }
            return callerCtx.bool("pre_tool_use_gated") ?? false
        }()

        if peerInfo.isAntigravityLineage && preToolUseGated {
            let consumed = await peerVerifier.consumePreToolGate(
                windowId: window.window_id,
                toolName: method,
                allowForeground: allowForeground
            )
            if consumed {
                return
            }
        }

        // 2. Check 15-minute background session lease ONLY when allowForeground is false
        //    (foreground focus/cursor borrow ALWAYS requires explicit per-call confirmation!).
        if !allowForeground, await peerVerifier.hasValidLease(peerPid: peerPid, bundleId: window.bundle_id) {
            return
        }

        // 3. Out-of-band non-blocking macOS approval panel
        let approved = await ApprovalAlertPresenter.requestUserApproval(
            appName: window.app_name,
            bundleId: window.bundle_id,
            windowTitle: window.title,
            methodName: method,
            peerPath: peerInfo.executablePath,
            allowForeground: allowForeground,
            timeoutSeconds: 30.0,
            isClientConnected: isClientConnected
        )

        guard approved, isClientConnected(), !(await AutomationControlState.shared.isPaused()) else {
            throw DaemonRpcError.policyDenied(
                bundleId: window.bundle_id,
                tier: .ask,
                message: "User denied (or request timed out/disconnected for) action '\(method)' on '\(window.app_name)' (\(window.bundle_id))."
            )
        }

        if !allowForeground {
            await peerVerifier.grantLease(peerPid: peerPid, bundleId: window.bundle_id)
        }
    }

    private func withTargetIndicator<T: Sendable>(
        appName: String,
        operation: () async throws -> T
    ) async throws -> T {
        let startState = await AutomationControlState.shared.beginTarget(appName)
        onStatusChange?(startState.currentTarget, startState.paused)
        do {
            let result = try await operation()
            let endState = await AutomationControlState.shared.endTarget(startState.token)
            onStatusChange?(endState.currentTarget, endState.paused)
            return result
        } catch {
            let endState = await AutomationControlState.shared.endTarget(startState.token)
            onStatusChange?(endState.currentTarget, endState.paused)
            throw error
        }
    }
}
