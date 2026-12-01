import CoreGraphics
import Foundation

/// Bidirectional coordinate converter across:
/// - `window_points`: logical points relative to the window's top-left `(0, 0)`
/// - `image_px`: downscaled (`<= 1280px`) screenshot pixel coordinates
/// - `screen_points`: global Quartz top-left Y-down display points (supports negative secondary-monitor origins)
public struct CoordinateMapper: Sendable {
    public static let maxScreenshotLongEdgePx: Int = 1280

    public let windowBoundsScreen: CGRect
    public let displayBackingScale: Double
    public let imageSizePx: IntSizeDTO
    public let pxPerPointX: Double
    public let pxPerPointY: Double

    public init(
        windowBoundsScreen: CGRect,
        displayBackingScale: Double = 2.0,
        actualImageSizePx: IntSizeDTO? = nil
    ) {
        self.windowBoundsScreen = windowBoundsScreen
        let safeScale = max(1.0, displayBackingScale)
        self.displayBackingScale = safeScale

        let computedSize = actualImageSizePx ?? Self.computeTargetImageSizePx(
            windowSizePoints: windowBoundsScreen.size,
            backingScale: safeScale,
            maxLongEdgePx: Self.maxScreenshotLongEdgePx
        )
        self.imageSizePx = computedSize

        let wPts = max(1.0, Double(windowBoundsScreen.width))
        let hPts = max(1.0, Double(windowBoundsScreen.height))
        self.pxPerPointX = Double(computedSize.width) / wPts
        self.pxPerPointY = Double(computedSize.height) / hPts
    }

    public static func computeTargetImageSizePx(
        windowSizePoints: CGSize,
        backingScale: Double,
        maxLongEdgePx: Int = maxScreenshotLongEdgePx
    ) -> IntSizeDTO {
        let nativeW = max(1.0, Double(windowSizePoints.width) * max(1.0, backingScale))
        let nativeH = max(1.0, Double(windowSizePoints.height) * max(1.0, backingScale))
        let nativeLongEdge = max(nativeW, nativeH)

        if nativeLongEdge <= Double(maxLongEdgePx) {
            return IntSizeDTO(
                width: max(1, Int(nativeW.rounded())),
                height: max(1, Int(nativeH.rounded()))
            )
        }

        let ratio = Double(maxLongEdgePx) / nativeLongEdge
        return IntSizeDTO(
            width: max(1, Int((nativeW * ratio).rounded())),
            height: max(1, Int((nativeH * ratio).rounded()))
        )
    }

    public var transformDTO: CoordinateTransformDTO {
        CoordinateTransformDTO(
            windowBoundsScreen: RectDTO(windowBoundsScreen),
            windowSizePoints: SizeDTO(windowBoundsScreen.size),
            displayBackingScale: displayBackingScale,
            imageSizePx: imageSizePx,
            pxPerPoint: PointDTO(x: pxPerPointX, y: pxPerPointY),
            elementRectSpace: .windowPoints,
            defaultInputSpace: .windowPoints
        )
    }

    /// Converts an input `(x, y)` in `space` to window-local logical points (`window_points`).
    public func toWindowPoints(_ point: CGPoint, from space: CoordinateSpace) -> CGPoint {
        switch space {
        case .windowPoints:
            return point
        case .imagePx:
            return CGPoint(
                x: Double(point.x) / pxPerPointX,
                y: Double(point.y) / pxPerPointY
            )
        case .screenPoints:
            return CGPoint(
                x: point.x - windowBoundsScreen.origin.x,
                y: point.y - windowBoundsScreen.origin.y
            )
        }
    }

    /// Converts an input `(x, y)` in `space` to global Quartz `screen_points`.
    public func toScreenPoints(_ point: CGPoint, from space: CoordinateSpace) -> CGPoint {
        let winPt = toWindowPoints(point, from: space)
        return CGPoint(
            x: windowBoundsScreen.origin.x + winPt.x,
            y: windowBoundsScreen.origin.y + winPt.y
        )
    }

    /// Converts window-local logical points to screenshot `image_px`.
    public func windowPointsToImagePx(_ winPoint: CGPoint) -> CGPoint {
        CGPoint(
            x: (Double(winPoint.x) * pxPerPointX).rounded(),
            y: (Double(winPoint.y) * pxPerPointY).rounded()
        )
    }

    /// Converts a global Quartz `screen_points` rect (e.g. from `AXPosition`/`AXSize`)
    /// into window-local `window_points`.
    public func screenRectToWindowRect(_ screenRect: CGRect) -> CGRect {
        CGRect(
            x: screenRect.origin.x - windowBoundsScreen.origin.x,
            y: screenRect.origin.y - windowBoundsScreen.origin.y,
            width: screenRect.size.width,
            height: screenRect.size.height
        )
    }

    /// Validates that `point` (in `space`) lands strictly inside the target window's bounds,
    /// returning `(windowPoints, screenPoints)` or throwing `INVALID_PARAMS`.
    public func resolveValidatedTargetPoint(
        _ point: CGPoint,
        in space: CoordinateSpace
    ) throws -> (windowPoint: CGPoint, screenPoint: CGPoint) {
        let winPt = toWindowPoints(point, from: space)
        let w = windowBoundsScreen.width
        let h = windowBoundsScreen.height
        guard winPt.x >= 0, winPt.y >= 0, winPt.x < w, winPt.y < h else {
            throw DaemonRpcError.invalidParams(
                "Coordinate (\(point.x), \(point.y)) in \(space.rawValue) resolves to window_points (\(winPt.x), \(winPt.y)), outside window bounds (0..\(w), 0..\(h)).",
                hint: "Check coord_space ('window_points', 'image_px', or 'screen_points') and get_window_state.coordinate_space."
            )
        }
        let screenPt = CGPoint(
            x: windowBoundsScreen.origin.x + winPt.x,
            y: windowBoundsScreen.origin.y + winPt.y
        )
        return (winPt, screenPt)
    }

    /// Resolves the active display's Retina backing scale factor for a global Quartz window rect.
    /// When a window spans multiple monitors, picks the display with the largest intersection area.
    public static func backingScaleFactor(forWindowBounds bounds: CGRect) -> Double {
        var displayCount: UInt32 = 0
        var displayIDs = [CGDirectDisplayID](repeating: 0, count: 8)
        let err = CGGetDisplaysWithRect(bounds, UInt32(displayIDs.count), &displayIDs, &displayCount)

        var targetDisplay = CGMainDisplayID()
        if err == .success && displayCount > 0 {
            let matched = displayIDs.prefix(Int(displayCount))
            var bestArea: CGFloat = -1
            for disp in matched {
                let dispBounds = CGDisplayBounds(disp)
                let inter = bounds.intersection(dispBounds)
                let area = inter.isNull ? 0 : (inter.width * inter.height)
                if area > bestArea {
                    bestArea = area
                    targetDisplay = disp
                }
            }
        }

        guard let mode = CGDisplayCopyDisplayMode(targetDisplay) else {
            return 2.0
        }
        let pointWidth = max(1, mode.width)
        let pixelWidth = max(1, mode.pixelWidth)
        return Double(pixelWidth) / Double(pointWidth)
    }
}
