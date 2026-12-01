import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

public struct AXExtractionResult: Sendable {
    public let snapshotId: String
    public let tree: [AXNodeDTO]
    public let interactiveRefCount: Int
    public let totalEmittedNodes: Int
    public let truncated: Bool
    public let electronActivated: Bool
}

@AXActor
public final class AXTreeExtractor {
    public static let shared = AXTreeExtractor()

    private static let interactiveRoles: Set<String> = [
        "AXButton",
        "AXPopUpButton",
        "AXMenuButton",
        "AXCheckBox",
        "AXRadioButton",
        "AXTextField",
        "AXTextArea",
        "AXSearchField",
        "AXComboBox",
        "AXSecureTextField",
        "AXMenuItem",
        "AXMenuBarItem",
        "AXTab",
        "AXLink",
        "AXSlider",
        "AXIncrementor",
        "AXDisclosureTriangle",
        "AXColorWell",
        "AXSegmentedControl",
        "AXSwitch"
    ]

    private static let semanticContextRoles: Set<String> = [
        "AXStaticText",
        "AXHeading",
        "AXValueIndicator",
        "AXToolbar",
        "AXTabGroup",
        "AXSheet",
        "AXDialog",
        "AXRow",
        "AXCell",
        "AXOutlineRow"
    ]

    private static let collapsibleContainerRoles: Set<String> = [
        "AXGroup",
        "AXSplitGroup",
        "AXScrollArea",
        "AXLayoutArea",
        "AXLayoutItem",
        "AXWebArea",
        "AXList",
        "AXSection",
        "AXGenericElement",
        "AXUnknown"
    ]

    private static let meaningfulActions: Set<String> = [
        kAXPressAction,
        kAXConfirmAction,
        kAXShowMenuAction,
        kAXIncrementAction,
        kAXDecrementAction,
        kAXPickAction,
        "AXOpen"
    ]

    private var warmedElectronPids = Set<pid_t>()

    private init() {}

    public func extractWindowTree(
        windowInfo: WindowInfoDTO,
        isElectronOrChromium: Bool,
        mapper: CoordinateMapper,
        maxNodes: Int = 250,
        filterRole: String? = nil
    ) async throws -> AXExtractionResult {
        guard AXIsProcessTrusted() else {
            throw DaemonRpcError.accessibilityMissing()
        }

        pruneExitedElectronPids()

        let appElement = AXHelpers.createApplicationElement(pid: windowInfo.pid)
        var electronActivated = false

        if isElectronOrChromium {
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            _ = AXUIElementSetAttributeValue(appElement, "AXEnhancedUserInterface" as CFString, kCFBooleanTrue)
            electronActivated = true
        }

        guard var axWindow = AXHelpers.findAXWindow(appElement: appElement, matching: windowInfo) else {
            // Probe whether AX timed out vs app simply has no exposed AXWindows
            let (_, err) = AXHelpers.copyAttributeWithError(appElement, kAXWindowsAttribute)
            if err == .cannotComplete {
                throw DaemonRpcError.axTimeout(bundleId: windowInfo.bundle_id)
            }
            let snapId = SnapshotStore.shared.nextSnapshotId(for: windowInfo.window_id)
            SnapshotStore.shared.saveSnapshot(snapshotId: snapId, windowId: windowInfo.window_id, elements: [:])
            return AXExtractionResult(
                snapshotId: snapId,
                tree: [],
                interactiveRefCount: 0,
                totalEmittedNodes: 0,
                truncated: false,
                electronActivated: electronActivated
            )
        }

        // Warmup retry for freshly activated Electron/Chromium renderers whose AX tree takes ~100ms to populate
        if isElectronOrChromium && !warmedElectronPids.contains(windowInfo.pid) {
            warmedElectronPids.insert(windowInfo.pid)
            let initialChildren = AXHelpers.elements(axWindow, kAXChildrenAttribute)
            if initialChildren.count <= 2 {
                try? await Task.sleep(for: .milliseconds(120))
                if let refreshed = AXHelpers.findAXWindow(appElement: appElement, matching: windowInfo) {
                    axWindow = refreshed
                }
            }
        } else if AXHelpers.elements(axWindow, kAXChildrenAttribute).isEmpty {
            // Non-Electron hybrid apps (e.g. Flutter/CEF) that still honor AXManualAccessibility
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }

        let clampedMaxNodes = min(max(20, maxNodes), 500)
        let deadline = Date().addingTimeInterval(1.45)
        let normalizedRoleFilter = filterRole?.trimmingCharacters(in: .whitespacesAndNewlines)

        var state = TraversalState(
            mapper: mapper,
            maxDepth: 28,
            maxVisitedRawNodes: 4000,
            maxEmittedNodes: clampedMaxNodes,
            deadline: deadline,
            roleFilter: (normalizedRoleFilter?.isEmpty == false) ? normalizedRoleFilter : nil
        )

        let rootChildren = AXHelpers.elements(axWindow, kAXChildrenAttribute)
        var emittedTree: [AXNodeDTO] = []
        for child in rootChildren {
            if state.shouldStop {
                state.truncated = true
                break
            }
            let nodes = traverse(element: child, depth: 0, state: &state)
            emittedTree.append(contentsOf: nodes)
        }

        let snapshotId = SnapshotStore.shared.nextSnapshotId(for: windowInfo.window_id)
        SnapshotStore.shared.saveSnapshot(
            snapshotId: snapshotId,
            windowId: windowInfo.window_id,
            elements: state.storedElements
        )

        return AXExtractionResult(
            snapshotId: snapshotId,
            tree: emittedTree,
            interactiveRefCount: state.nextRefIndex - 1,
            totalEmittedNodes: state.emittedCount,
            truncated: state.truncated,
            electronActivated: electronActivated
        )
    }

    private func pruneExitedElectronPids() {
        guard warmedElectronPids.count > 32 else { return }
        warmedElectronPids = warmedElectronPids.filter { pid in
            Darwin.kill(pid, 0) == 0 || errno == EPERM
        }
    }

    private struct TraversalState {
        let mapper: CoordinateMapper
        let maxDepth: Int
        let maxVisitedRawNodes: Int
        let maxEmittedNodes: Int
        let deadline: Date
        let roleFilter: String?

        var visitedRawCount: Int = 0
        var emittedCount: Int = 0
        var nextRefIndex: Int = 1
        var truncated: Bool = false
        var timedOut: Bool = false
        var storedElements: [String: SnapshotStore.StoredElement] = [:]

        var shouldStop: Bool {
            if timedOut || emittedCount >= maxEmittedNodes || visitedRawCount >= maxVisitedRawNodes {
                return true
            }
            return Date() >= deadline
        }
    }

    private func traverse(
        element: AXUIElement,
        depth: Int,
        state: inout TraversalState
    ) -> [AXNodeDTO] {
        if state.shouldStop || depth > state.maxDepth {
            state.truncated = true
            return []
        }
        state.visitedRawCount += 1

        let (roleRaw, roleErr) = AXHelpers.copyAttributeWithError(element, kAXRoleAttribute)
        if roleErr == .cannotComplete {
            state.timedOut = true
            state.truncated = true
            return []
        }
        guard let roleStr = roleRaw as? String else {
            return []
        }
        let role = roleStr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !role.isEmpty else { return [] }

        let screenRect = AXHelpers.frameScreen(element)
        let windowRect = screenRect.map { state.mapper.screenRectToWindowRect($0) }

        let subrole = AXHelpers.string(element, kAXSubroleAttribute, maxLength: 80)
        let isSecureField = (role == "AXSecureTextField") || (subrole == "AXSecureTextField")

        let title = AXHelpers.string(element, kAXTitleAttribute, maxLength: SnapshotStore.fingerprintTitleMaxLength)
        let desc = AXHelpers.string(element, kAXDescriptionAttribute, maxLength: SnapshotStore.fingerprintDescMaxLength)
        // Never query kAXValueAttribute on secure password fields (covers both role and subrole!)
        let rawVal: String? = isSecureField
            ? "[REDACTED_SECURE_FIELD]"
            : AXHelpers.string(element, kAXValueAttribute, maxLength: 300)
        let placeholder = AXHelpers.string(element, kAXPlaceholderValueAttribute, maxLength: 160)
        let identifier = AXHelpers.string(element, kAXIdentifierAttribute, maxLength: SnapshotStore.fingerprintIdentMaxLength)
        let enabled = AXHelpers.bool(element, kAXEnabledAttribute) ?? true
        let focused = AXHelpers.bool(element, kAXFocusedAttribute) ?? false
        let selected = AXHelpers.bool(element, kAXSelectedAttribute)
        let expanded = AXHelpers.bool(element, kAXExpandedAttribute)

        let rawActions = AXHelpers.actions(element)
        let relevantActions = rawActions.filter { Self.meaningfulActions.contains($0) }

        let isExplicitInteractiveRole = Self.interactiveRoles.contains(role) || isSecureField
        let hasActionableCapability = isExplicitInteractiveRole || !relevantActions.isEmpty
        let hasVisibleBounds = (screenRect == nil) || ((screenRect?.width ?? 0) >= 2 && (screenRect?.height ?? 0) >= 2)
        let isInteractive = hasActionableCapability && hasVisibleBounds

        let hasTextualSignal = (title != nil) || (desc != nil) || (rawVal != nil) || (placeholder != nil)
        let isSemanticContext = Self.semanticContextRoles.contains(role) && hasTextualSignal && hasVisibleBounds

        let matchesRoleFilter: Bool = {
            guard let roleFilter = state.roleFilter else { return true }
            return role.caseInsensitiveCompare(roleFilter) == .orderedSame
        }()

        let isAnonymousContainer = Self.collapsibleContainerRoles.contains(role)
            && !isInteractive
            && title == nil
            && desc == nil
            && rawVal == nil

        let shouldSkipRedundantLeafChildren = (role == "AXButton" || role == "AXMenuItem" || role == "AXCheckBox" || role == "AXRadioButton")
            && (title != nil || desc != nil)

        // Pre-order emit reservation for nodes we know will be emitted, so `e1, e2, ...` are ordered
        // top-down and hitting `maxEmittedNodes` in children NEVER discards the subtree.
        let willDefinitelyEmit = matchesRoleFilter && !isAnonymousContainer && (isInteractive || isSemanticContext || hasTextualSignal)

        var reservedRefId: String? = nil
        if willDefinitelyEmit {
            if state.emittedCount >= state.maxEmittedNodes {
                state.truncated = true
                return []
            }
            state.emittedCount += 1
            if isInteractive {
                let ref = "e\(state.nextRefIndex)"
                state.nextRefIndex += 1
                reservedRefId = ref
                let fingerprint = SnapshotStore.formatFingerprint(title: title, desc: desc, identifier: identifier)
                state.storedElements[ref] = SnapshotStore.StoredElement(
                    element: element,
                    refId: ref,
                    role: role,
                    labelFingerprint: fingerprint,
                    rectWindowPoints: windowRect,
                    rectScreenPoints: screenRect
                )
            }
        }

        var childDTOs: [AXNodeDTO] = []
        if !shouldSkipRedundantLeafChildren && depth < state.maxDepth && !state.shouldStop {
            // Prefer visible children on large lists/tables to avoid 10,000 offscreen rows
            let rawChildren: [AXUIElement]
            if role == "AXTable" || role == "AXOutline" || role == "AXList" {
                let visible = AXHelpers.elements(element, kAXVisibleChildrenAttribute)
                rawChildren = visible.isEmpty ? Array(AXHelpers.elements(element, kAXChildrenAttribute).prefix(60)) : visible
            } else {
                rawChildren = AXHelpers.elements(element, kAXChildrenAttribute)
            }

            for child in rawChildren {
                if state.shouldStop {
                    state.truncated = true
                    break
                }
                let extracted = traverse(element: child, depth: depth + 1, state: &state)
                childDTOs.append(contentsOf: extracted)
            }
        }

        if willDefinitelyEmit {
            let node = AXNodeDTO(
                refId: reservedRefId,
                role: role,
                subrole: subrole,
                title: title,
                description: desc,
                value: rawVal,
                placeholder: placeholder,
                identifier: identifier,
                enabled: enabled,
                focused: focused,
                selected: selected,
                expanded: expanded,
                actions: isInteractive ? relevantActions : [],
                rect: windowRect.map { RectDTO($0) },
                depth: depth,
                children: childDTOs.isEmpty ? nil : childDTOs
            )
            return [node]
        }

        // Collapse filtered-out nodes and anonymous wrapper containers directly into their kept children
        if !matchesRoleFilter || isAnonymousContainer {
            return childDTOs
        }

        // Prune purely decorative leaf elements with no kept children
        if childDTOs.isEmpty {
            return []
        }

        // Non-anonymous structural wrapper with kept children: if budget is full, promote children
        // rather than discarding the already-counted subtree!
        if state.emittedCount >= state.maxEmittedNodes {
            state.truncated = true
            return childDTOs
        }

        state.emittedCount += 1
        let wrapperNode = AXNodeDTO(
            refId: nil,
            role: role,
            subrole: subrole,
            title: title,
            description: desc,
            value: rawVal,
            placeholder: placeholder,
            identifier: identifier,
            enabled: enabled,
            focused: focused,
            selected: selected,
            expanded: expanded,
            actions: [],
            rect: windowRect.map { RectDTO($0) },
            depth: depth,
            children: childDTOs
        )
        return [wrapperNode]
    }
}
