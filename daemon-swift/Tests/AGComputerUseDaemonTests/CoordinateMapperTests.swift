import CoreGraphics
import Testing
@testable import AGComputerUseCore

@Suite("CoordinateMapper Multi-Monitor & Retina Tests")
struct CoordinateMapperTests {
    @Test("Downscales large Retina window to <= 1280px long edge while preserving aspect ratio")
    func downscaleRetinaWindow() {
        // Secondary left monitor at (-1512, 38), logical size 1512x945 @ 2x Retina (native 3024x1890)
        let bounds = CGRect(x: -1512, y: 38, width: 1512, height: 945)
        let mapper = CoordinateMapper(windowBoundsScreen: bounds, displayBackingScale: 2.0)

        #expect(mapper.imageSizePx.width == 1280)
        #expect(mapper.imageSizePx.height == 800)

        // Center of screenshot (640, 400) -> center of window (756, 472.5) -> global (-756, 510.5)
        let winPt = mapper.toWindowPoints(CGPoint(x: 640, y: 400), from: .imagePx)
        #expect(abs(winPt.x - 756.0) < 0.01)
        #expect(abs(winPt.y - 472.5) < 0.01)

        let screenPt = mapper.toScreenPoints(CGPoint(x: 640, y: 400), from: .imagePx)
        #expect(abs(screenPt.x - (-756.0)) < 0.01)
        #expect(abs(screenPt.y - 510.5) < 0.01)

        // Round-trip back to image_px
        let roundTripPx = mapper.windowPointsToImagePx(winPt)
        #expect(roundTripPx == CGPoint(x: 640, y: 400))
    }

    @Test("Does not upscale small windows whose native Retina pixels are <= 1280px")
    func smallCalculatorWindowNoUpscale() {
        // Calculator-like window: 232x392 logical points @ 2x Retina -> 464x784 native pixels
        let bounds = CGRect(x: 420, y: 180, width: 232, height: 392)
        let mapper = CoordinateMapper(windowBoundsScreen: bounds, displayBackingScale: 2.0)

        #expect(mapper.imageSizePx.width == 464)
        #expect(mapper.imageSizePx.height == 784)
        #expect(abs(mapper.pxPerPointX - 2.0) < 0.0001)
        #expect(abs(mapper.pxPerPointY - 2.0) < 0.0001)
    }

    @Test("Rejects coordinates outside target window bounds")
    func outOfBoundsValidation() throws {
        let bounds = CGRect(x: 100, y: 200, width: 400, height: 300)
        let mapper = CoordinateMapper(windowBoundsScreen: bounds, displayBackingScale: 2.0)

        // Valid interior point
        let valid = try mapper.resolveValidatedTargetPoint(CGPoint(x: 50, y: 60), in: .windowPoints)
        #expect(valid.screenPoint == CGPoint(x: 150, y: 260))

        // Negative window_points must throw INVALID_PARAMS (-32602)
        #expect(throws: DaemonRpcError.self) {
            _ = try mapper.resolveValidatedTargetPoint(CGPoint(x: -5, y: 20), in: .windowPoints)
        }

        // Beyond right edge must throw INVALID_PARAMS
        #expect(throws: DaemonRpcError.self) {
            _ = try mapper.resolveValidatedTargetPoint(CGPoint(x: 400, y: 100), in: .windowPoints)
        }
    }
}
