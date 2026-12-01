import ApplicationServices
import CoreGraphics
import Foundation

/// Per-window ephemeral handle table (`e1`, `e2`, ...) and captured screenshot dimension cache
/// isolated to `@AXActor`. Replacing a window's snapshot immediately invalidates prior handles
/// for that window, and snapshots older than `ttlSeconds` (default 5 minutes) expire automatically.
@AXActor
public final class SnapshotStore {
    public static let shared = SnapshotStore()

    public static let fingerprintTitleMaxLength: Int = 240
    public static let fingerprintDescMaxLength: Int = 240
    public static let fingerprintIdentMaxLength: Int = 120

    public struct StoredElement {
        public let element: AXUIElement
        public let refId: String
        public let role: String
        public let labelFingerprint: String
        public let rectWindowPoints: CGRect?
        public let rectScreenPoints: CGRect?

        public init(
            element: AXUIElement,
            refId: String,
            role: String,
            labelFingerprint: String,
            rectWindowPoints: CGRect?,
            rectScreenPoints: CGRect?
        ) {
            self.element = element
            self.refId = refId
            self.role = role
            self.labelFingerprint = labelFingerprint
            self.rectWindowPoints = rectWindowPoints
            self.rectScreenPoints = rectScreenPoints
        }
    }

    private struct WindowSnapshot {
        let snapshotId: String
        let windowId: UInt32
        let createdAt: Date
        let elementsByRef: [String: StoredElement]
        var actualImageSizePx: IntSizeDTO?
    }

    private let ttlSeconds: TimeInterval
    private var counter: UInt64 = 0
    private var activeSnapshotsByWindow: [UInt32: WindowSnapshot] = [:]

    public init(ttlSeconds: TimeInterval = 300.0) {
        self.ttlSeconds = ttlSeconds
    }

    public func nextSnapshotId(for windowId: UInt32) -> String {
        counter &+= 1
        return "snap_\(windowId)_\(counter)"
    }

    /// Stores a new snapshot for `windowId`, invalidating any previous snapshot handles on that window.
    public func saveSnapshot(
        snapshotId: String,
        windowId: UInt32,
        elements: [String: StoredElement],
        actualImageSizePx: IntSizeDTO? = nil
    ) {
        purgeExpired()
        activeSnapshotsByWindow[windowId] = WindowSnapshot(
            snapshotId: snapshotId,
            windowId: windowId,
            createdAt: Date(),
            elementsByRef: elements,
            actualImageSizePx: actualImageSizePx
        )
    }

    /// Updates the actual captured screenshot pixel dimensions for an active snapshot so
    /// subsequent `image_px` coordinate transforms match the delivered screenshot exactly.
    public func updateImageSizePx(
        windowId: UInt32,
        snapshotId: String,
        imageSizePx: IntSizeDTO?
    ) {
        guard let imageSizePx,
              var snapshot = activeSnapshotsByWindow[windowId],
              snapshot.snapshotId == snapshotId else {
            return
        }
        snapshot.actualImageSizePx = imageSizePx
        activeSnapshotsByWindow[windowId] = snapshot
    }

    public func latestImageSizePx(for windowId: UInt32) -> IntSizeDTO? {
        purgeExpired()
        return activeSnapshotsByWindow[windowId]?.actualImageSizePx
    }

    /// Resolves and validates `(windowId, refId, optional snapshotId)` against live AX state.
    public func resolveValidatedElement(
        windowId: UInt32,
        refId: String,
        expectedSnapshotId: String? = nil
    ) throws -> StoredElement {
        purgeExpired()

        guard let snapshot = activeSnapshotsByWindow[windowId] else {
            throw DaemonRpcError.elementHandleStale(
                refId,
                reason: "No active snapshot exists for window \(windowId) (expired or not yet captured)."
            )
        }

        if let expectedSnapshotId, !expectedSnapshotId.isEmpty, expectedSnapshotId != snapshot.snapshotId {
            throw DaemonRpcError.elementHandleStale(
                refId,
                reason: "Snapshot '\(expectedSnapshotId)' was superseded by '\(snapshot.snapshotId)'."
            )
        }

        guard let stored = snapshot.elementsByRef[refId] else {
            throw DaemonRpcError.elementHandleStale(
                refId,
                reason: "Handle '\(refId)' does not exist in snapshot '\(snapshot.snapshotId)'."
            )
        }

        // Verify the underlying AXUIElement is still alive and has not mutated into a different control
        guard let liveRole = AXHelpers.string(stored.element, kAXRoleAttribute) else {
            throw DaemonRpcError.elementHandleStale(
                refId,
                reason: "Underlying UI element was destroyed or detached from the window."
            )
        }

        if liveRole != stored.role {
            throw DaemonRpcError.elementHandleStale(
                refId,
                reason: "Element role changed from '\(stored.role)' to '\(liveRole)'."
            )
        }

        // Always verify label fingerprint (even at 0pt drift!) so an in-place button mutation
        // (e.g. "Cancel" -> "Delete") is caught immediately before clicking.
        if !stored.labelFingerprint.isEmpty {
            let liveLabel = Self.computeFingerprint(element: stored.element)
            if liveLabel != stored.labelFingerprint {
                throw DaemonRpcError.elementHandleStale(
                    refId,
                    reason: "Element label mutated from '\(stored.labelFingerprint)' to '\(liveLabel)'."
                )
            }
        }

        let liveFrame = AXHelpers.frameScreen(stored.element)
        if let oldScreen = stored.rectScreenPoints, let liveScreen = liveFrame, stored.labelFingerprint.isEmpty {
            let drift = hypot(liveScreen.midX - oldScreen.midX, liveScreen.midY - oldScreen.midY)
            if drift > 120.0 {
                throw DaemonRpcError.elementHandleStale(
                    refId,
                    reason: "Unlabeled element moved by \(Double(drift).clampedInt())pt since snapshot."
                )
            }
        }

        return StoredElement(
            element: stored.element,
            refId: stored.refId,
            role: liveRole,
            labelFingerprint: stored.labelFingerprint,
            rectWindowPoints: stored.rectWindowPoints,
            rectScreenPoints: liveFrame ?? stored.rectScreenPoints
        )
    }

    public static func formatFingerprint(title: String?, desc: String?, identifier: String?) -> String {
        let t = title ?? ""
        let d = desc ?? ""
        let i = identifier ?? ""
        if t.isEmpty && d.isEmpty && i.isEmpty {
            return ""
        }
        return "\(t)|\(d)|\(i)"
    }

    public static func computeFingerprint(element: AXUIElement) -> String {
        let title = AXHelpers.string(element, kAXTitleAttribute, maxLength: fingerprintTitleMaxLength)
        let desc = AXHelpers.string(element, kAXDescriptionAttribute, maxLength: fingerprintDescMaxLength)
        let ident = AXHelpers.string(element, kAXIdentifierAttribute, maxLength: fingerprintIdentMaxLength)
        return formatFingerprint(title: title, desc: desc, identifier: ident)
    }

    private func purgeExpired() {
        let cutoff = Date().addingTimeInterval(-ttlSeconds)
        activeSnapshotsByWindow = activeSnapshotsByWindow.filter { $0.value.createdAt >= cutoff }
    }
}
