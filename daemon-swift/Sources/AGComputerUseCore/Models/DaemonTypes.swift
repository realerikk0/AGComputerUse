import Foundation
import CoreGraphics

public extension Double {
    /// Safely clamps and rounds a floating-point value into an `Int32` without trapping on overflow or NaN.
    func clampedInt32(min minVal: Int32 = -50_000, max maxVal: Int32 = 50_000) -> Int32 {
        guard isFinite else { return 0 }
        let clamped = Swift.min(Swift.max(self.rounded(), Double(minVal)), Double(maxVal))
        return Int32(clamped)
    }

    /// Safely clamps and rounds a floating-point value into an `Int` without trapping on overflow or NaN.
    func clampedInt(min minVal: Int = -1_000_000, max maxVal: Int = 1_000_000) -> Int {
        guard isFinite else { return 0 }
        let clamped = Swift.min(Swift.max(self.rounded(), Double(minVal)), Double(maxVal))
        return Int(clamped)
    }
}

public enum DaemonConstants {
    public static let version = "0.1.0"
    public static let bundleIdentifier = "com.agcomputeruse.daemon"
    public static let defaultIdleTimeoutSeconds: TimeInterval = 900.0
    public static let maxJsonRpcFrameBytes: Int = 16 * 1024 * 1024 // 16 MiB
}

public enum DaemonExitCode {
    public static let clean: Int32 = 0
    public static let startupFailure: Int32 = 1
    /// Distinct exit code returned when another healthy daemon instance already holds `daemon.lock`.
    public static let alreadyRunning: Int32 = 42
}

public struct RuntimePaths: Sendable {
    public let runtimeDir: URL
    public let socketPath: String
    public let daemonLockPath: String
    public let spawnLockPath: String
    public let screenshotCacheDir: URL
    public let policyFileURL: URL

    public init(environment: [String: String] = ProcessInfo.processInfo.environment) {
        let home = FileManager.default.homeDirectoryForCurrentUser
        if let customRuntime = environment["AG_CU_RUNTIME_DIR"], !customRuntime.isEmpty {
            self.runtimeDir = URL(fileURLWithPath: (customRuntime as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            self.runtimeDir = home
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Application Support", isDirectory: true)
                .appendingPathComponent("AGComputerUse", isDirectory: true)
        }
        self.socketPath = runtimeDir.appendingPathComponent("daemon.sock").path
        self.daemonLockPath = runtimeDir.appendingPathComponent("daemon.lock").path
        self.spawnLockPath = runtimeDir.appendingPathComponent("spawn.lock").path

        if let customCache = environment["AG_CU_SCREENSHOT_DIR"], !customCache.isEmpty {
            self.screenshotCacheDir = URL(fileURLWithPath: (customCache as NSString).expandingTildeInPath, isDirectory: true)
        } else {
            self.screenshotCacheDir = home
                .appendingPathComponent("Library", isDirectory: true)
                .appendingPathComponent("Caches", isDirectory: true)
                .appendingPathComponent("AGComputerUse", isDirectory: true)
                .appendingPathComponent("screenshots", isDirectory: true)
        }

        if let customPolicy = environment["AG_CU_POLICY_PATH"], !customPolicy.isEmpty {
            self.policyFileURL = URL(fileURLWithPath: (customPolicy as NSString).expandingTildeInPath)
        } else {
            self.policyFileURL = home
                .appendingPathComponent(".gemini", isDirectory: true)
                .appendingPathComponent("config", isDirectory: true)
                .appendingPathComponent("ag-computer-use-policy.json")
        }
    }

    public func ensureDirectoriesExist() throws {
        let fm = FileManager.default
        try fm.createDirectory(
            at: runtimeDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        try fm.createDirectory(
            at: screenshotCacheDir,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
    }
}

public enum CoordinateSpace: String, Codable, Sendable {
    case windowPoints = "window_points"
    case imagePx = "image_px"
    case screenPoints = "screen_points"
}

public enum PolicyTier: String, Codable, Sendable, Comparable {
    case allow = "allow"
    case ask = "ask"
    case viewOnly = "view_only"
    case deny = "deny"

    private var severity: Int {
        switch self {
        case .allow: return 0
        case .ask: return 1
        case .viewOnly: return 2
        case .deny: return 3
        }
    }

    public static func < (lhs: PolicyTier, rhs: PolicyTier) -> Bool {
        lhs.severity < rhs.severity
    }
}

public struct PointDTO: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double

    public init(x: Double, y: Double) {
        self.x = x
        self.y = y
    }

    public init(_ pt: CGPoint) {
        self.x = Double(pt.x)
        self.y = Double(pt.y)
    }

    public var cgPoint: CGPoint {
        CGPoint(x: x, y: y)
    }
}

public struct SizeDTO: Codable, Sendable, Equatable {
    public let width: Double
    public let height: Double

    public init(width: Double, height: Double) {
        self.width = width
        self.height = height
    }

    public init(_ sz: CGSize) {
        self.width = Double(sz.width)
        self.height = Double(sz.height)
    }
}

public struct IntSizeDTO: Codable, Sendable, Equatable {
    public let width: Int
    public let height: Int

    public init(width: Int, height: Int) {
        self.width = width
        self.height = height
    }
}

public struct RectDTO: Codable, Sendable, Equatable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = x
        self.y = y
        self.width = width
        self.height = height
    }

    public init(_ rect: CGRect) {
        self.x = Double(rect.origin.x)
        self.y = Double(rect.origin.y)
        self.width = Double(rect.size.width)
        self.height = Double(rect.size.height)
    }

    public var cgRect: CGRect {
        CGRect(x: x, y: y, width: width, height: height)
    }

    public var center: CGPoint {
        CGPoint(x: x + width * 0.5, y: y + height * 0.5)
    }
}

public struct CoordinateTransformDTO: Codable, Sendable, Equatable {
    public let window_bounds_screen: RectDTO
    public let window_size_points: SizeDTO
    public let display_backing_scale: Double
    public let image_size_px: IntSizeDTO
    public let px_per_point: PointDTO
    public let element_rect_space: CoordinateSpace
    public let default_input_space: CoordinateSpace

    public init(
        windowBoundsScreen: RectDTO,
        windowSizePoints: SizeDTO,
        displayBackingScale: Double,
        imageSizePx: IntSizeDTO,
        pxPerPoint: PointDTO,
        elementRectSpace: CoordinateSpace = .windowPoints,
        defaultInputSpace: CoordinateSpace = .windowPoints
    ) {
        self.window_bounds_screen = windowBoundsScreen
        self.window_size_points = windowSizePoints
        self.display_backing_scale = displayBackingScale
        self.image_size_px = imageSizePx
        self.px_per_point = pxPerPoint
        self.element_rect_space = elementRectSpace
        self.default_input_space = defaultInputSpace
    }
}

public struct WindowInfoDTO: Codable, Sendable, Equatable {
    public let window_id: UInt32
    public let pid: Int32
    public let bundle_id: String
    public let app_name: String
    public let title: String
    public let bounds_screen: RectDTO
    public let layer: Int
    public let alpha: Double
    public let is_minimized: Bool
    public let is_on_screen: Bool
    public let is_active_app: Bool
    public let policy_tier: PolicyTier

    public init(
        windowId: UInt32,
        pid: Int32,
        bundleId: String,
        appName: String,
        title: String,
        boundsScreen: RectDTO,
        layer: Int,
        alpha: Double,
        isMinimized: Bool,
        isOnScreen: Bool,
        isActiveApp: Bool,
        policyTier: PolicyTier
    ) {
        self.window_id = windowId
        self.pid = pid
        self.bundle_id = bundleId
        self.app_name = appName
        self.title = title
        self.bounds_screen = boundsScreen
        self.layer = layer
        self.alpha = alpha
        self.is_minimized = isMinimized
        self.is_on_screen = isOnScreen
        self.is_active_app = isActiveApp
        self.policy_tier = policyTier
    }
}

public struct AXNodeDTO: Codable, Sendable, Equatable {
    public let ref_id: String?
    public let role: String
    public let subrole: String?
    public let title: String?
    public let description: String?
    public let value: String?
    public let placeholder: String?
    public let identifier: String?
    public let enabled: Bool
    public let focused: Bool
    public let selected: Bool?
    public let expanded: Bool?
    public let actions: [String]
    public let rect: RectDTO?
    public let depth: Int
    public let children: [AXNodeDTO]?

    public init(
        refId: String?,
        role: String,
        subrole: String? = nil,
        title: String? = nil,
        description: String? = nil,
        value: String? = nil,
        placeholder: String? = nil,
        identifier: String? = nil,
        enabled: Bool = true,
        focused: Bool = false,
        selected: Bool? = nil,
        expanded: Bool? = nil,
        actions: [String] = [],
        rect: RectDTO? = nil,
        depth: Int = 0,
        children: [AXNodeDTO]? = nil
    ) {
        self.ref_id = refId
        self.role = role
        self.subrole = subrole
        self.title = title
        self.description = description
        self.value = value
        self.placeholder = placeholder
        self.identifier = identifier
        self.enabled = enabled
        self.focused = focused
        self.selected = selected
        self.expanded = expanded
        self.actions = actions
        self.rect = rect
        self.depth = depth
        self.children = (children?.isEmpty == true) ? nil : children
    }
}

public struct ScreenshotDTO: Codable, Sendable, Equatable {
    public let mode: String
    public let mime_type: String
    public let width_px: Int
    public let height_px: Int
    public let path: String?
    public let base64_data: String?

    public init(
        mode: String,
        mimeType: String = "image/jpeg",
        widthPx: Int,
        heightPx: Int,
        path: String? = nil,
        base64Data: String? = nil
    ) {
        self.mode = mode
        self.mime_type = mimeType
        self.width_px = widthPx
        self.height_px = heightPx
        self.path = path
        self.base64_data = base64Data
    }
}

public struct WindowStateDTO: Codable, Sendable {
    public let snapshot_id: String
    public let captured_at: String
    public let window: WindowInfoDTO
    public let coordinate_space: CoordinateTransformDTO
    public let tree: [AXNodeDTO]
    public let interactive_ref_count: Int
    public let total_emitted_nodes: Int
    public let truncated: Bool
    public let electron_accessibility_activated: Bool
    public let screenshot: ScreenshotDTO?

    public init(
        snapshotId: String,
        capturedAt: String,
        window: WindowInfoDTO,
        coordinateSpace: CoordinateTransformDTO,
        tree: [AXNodeDTO],
        interactiveRefCount: Int,
        totalEmittedNodes: Int,
        truncated: Bool,
        electronAccessibilityActivated: Bool,
        screenshot: ScreenshotDTO?
    ) {
        self.snapshot_id = snapshotId
        self.captured_at = capturedAt
        self.window = window
        self.coordinate_space = coordinateSpace
        self.tree = tree
        self.interactive_ref_count = interactiveRefCount
        self.total_emitted_nodes = totalEmittedNodes
        self.truncated = truncated
        self.electron_accessibility_activated = electronAccessibilityActivated
        self.screenshot = screenshot
    }
}

public struct PermissionsStatusDTO: Codable, Sendable {
    public let accessibility: Bool
    public let screen_recording: Bool

    public init(accessibility: Bool, screenRecording: Bool) {
        self.accessibility = accessibility
        self.screen_recording = screenRecording
    }
}

public struct SkyLightCapabilitiesDTO: Codable, Sendable {
    public let skyLightLoaded: Bool
    public let hiServicesLoaded: Bool
    public let mainConnectionId: UInt32
    public let hasGetProcessForPID: Bool
    public let hasAXUIElementGetWindow: Bool
    public let hasSLSMainConnectionID: Bool
    public let hasSLSGetWindowBounds: Bool
    public let hasSLPSPostEventRecordTo: Bool
    public let hasSLPSGetFrontProcess: Bool
    public let hasSLPSSetFrontProcessWithOptions: Bool
    public let hasSLEventPostToPid: Bool
    public let tier2FocusWithoutRaiseAvailable: Bool

    public init(
        skyLightLoaded: Bool,
        hiServicesLoaded: Bool,
        mainConnectionId: UInt32,
        hasGetProcessForPID: Bool,
        hasAXUIElementGetWindow: Bool,
        hasSLSMainConnectionID: Bool,
        hasSLSGetWindowBounds: Bool,
        hasSLPSPostEventRecordTo: Bool,
        hasSLPSGetFrontProcess: Bool,
        hasSLPSSetFrontProcessWithOptions: Bool,
        hasSLEventPostToPid: Bool
    ) {
        self.skyLightLoaded = skyLightLoaded
        self.hiServicesLoaded = hiServicesLoaded
        self.mainConnectionId = mainConnectionId
        self.hasGetProcessForPID = hasGetProcessForPID
        self.hasAXUIElementGetWindow = hasAXUIElementGetWindow
        self.hasSLSMainConnectionID = hasSLSMainConnectionID
        self.hasSLSGetWindowBounds = hasSLSGetWindowBounds
        self.hasSLPSPostEventRecordTo = hasSLPSPostEventRecordTo
        self.hasSLPSGetFrontProcess = hasSLPSGetFrontProcess
        self.hasSLPSSetFrontProcessWithOptions = hasSLPSSetFrontProcessWithOptions
        self.hasSLEventPostToPid = hasSLEventPostToPid
        self.tier2FocusWithoutRaiseAvailable = hasGetProcessForPID && hasSLPSPostEventRecordTo
    }
}

public struct PolicySummaryDTO: Codable, Sendable {
    public let policy_path: String
    public let policy_file_exists: Bool
    public let default_tier: PolicyTier
    public let require_ask_for_foreground: Bool

    public init(
        policyPath: String,
        policyFileExists: Bool,
        defaultTier: PolicyTier,
        requireAskForForeground: Bool
    ) {
        self.policy_path = policyPath
        self.policy_file_exists = policyFileExists
        self.default_tier = defaultTier
        self.require_ask_for_foreground = requireAskForForeground
    }
}

public struct HealthCheckDTO: Codable, Sendable {
    public let status: String
    public let daemon_pid: Int32
    public let daemon_version: String
    public let macos_version: String
    public let uptime_seconds: Double
    public let bundle_id: String
    public let bundle_path: String
    public let socket_path: String
    public let paused: Bool
    public let permissions: PermissionsStatusDTO
    public let skylight: SkyLightCapabilitiesDTO
    public let policy: PolicySummaryDTO

    public init(
        status: String = "ok",
        daemonPid: Int32,
        daemonVersion: String,
        macosVersion: String,
        uptimeSeconds: Double,
        bundleId: String,
        bundlePath: String,
        socketPath: String,
        paused: Bool,
        permissions: PermissionsStatusDTO,
        skylight: SkyLightCapabilitiesDTO,
        policy: PolicySummaryDTO
    ) {
        self.status = status
        self.daemon_pid = daemonPid
        self.daemon_version = daemonVersion
        self.macos_version = macosVersion
        self.uptime_seconds = uptimeSeconds
        self.bundle_id = bundleId
        self.bundle_path = bundlePath
        self.socket_path = socketPath
        self.paused = paused
        self.permissions = permissions
        self.skylight = skylight
        self.policy = policy
    }
}

public struct ActionResultDTO: Codable, Sendable {
    public let success: Bool
    public let tier_used: String
    public let action: String
    public let window_id: UInt32
    public let target_bundle_id: String
    public let ref_id: String?
    public let point_screen: PointDTO?
    public let details: String?

    public init(
        success: Bool,
        tierUsed: String,
        action: String,
        windowId: UInt32,
        targetBundleId: String,
        refId: String? = nil,
        pointScreen: PointDTO? = nil,
        details: String? = nil
    ) {
        self.success = success
        self.tier_used = tierUsed
        self.action = action
        self.window_id = windowId
        self.target_bundle_id = targetBundleId
        self.ref_id = refId
        self.point_screen = pointScreen
        self.details = details
    }
}
