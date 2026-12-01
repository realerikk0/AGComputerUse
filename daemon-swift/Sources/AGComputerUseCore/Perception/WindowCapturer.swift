import CoreGraphics
import Foundation
import ImageIO
import ScreenCaptureKit
import UniformTypeIdentifiers

public enum ScreenshotMode: String, Sendable {
    case none = "none"
    case inline = "inline"
    case file = "file"
}

/// On-demand single-window screenshot engine using `SCScreenshotManager.captureImage`.
/// Never creates or retains a persistent `SCStream`, preventing `replayd` CPU spikes
/// and display-wake assertions.
public actor WindowCapturer {
    public static let shared = WindowCapturer()

    private let maxCachedFiles: Int = 50
    private let maxCacheAgeSeconds: TimeInterval = 1800.0 // 30 minutes
    private let jpegQuality: Double = 0.80

    public init() {}

    public func captureWindow(
        windowInfo: WindowInfoDTO,
        snapshotId: String,
        mode: ScreenshotMode,
        backingScale: Double,
        cacheDir: URL
    ) async throws -> (screenshot: ScreenshotDTO?, actualImageSize: IntSizeDTO?) {
        guard mode != .none else {
            return (nil, nil)
        }

        if windowInfo.is_minimized {
            throw DaemonRpcError.windowMinimizedOrOffscreen(windowInfo.window_id)
        }

        guard CGPreflightScreenCaptureAccess() else {
            throw DaemonRpcError.screenCaptureMissing()
        }

        let shareable: SCShareableContent
        do {
            shareable = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        } catch {
            throw DaemonRpcError.screenCaptureMissing(detail: error.localizedDescription)
        }

        guard let scWindow = shareable.windows.first(where: { $0.windowID == windowInfo.window_id }) else {
            throw DaemonRpcError.windowMinimizedOrOffscreen(
                windowInfo.window_id,
                detail: "Window not present in SCShareableContent"
            )
        }

        let targetSize = CoordinateMapper.computeTargetImageSizePx(
            windowSizePoints: windowInfo.bounds_screen.cgRect.size,
            backingScale: backingScale,
            maxLongEdgePx: CoordinateMapper.maxScreenshotLongEdgePx
        )

        let filter = SCContentFilter(desktopIndependentWindow: scWindow)
        let config = SCStreamConfiguration()
        config.width = targetSize.width
        config.height = targetSize.height
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        config.scalesToFit = true

        let cgImage: CGImage
        do {
            cgImage = try await SCScreenshotManager.captureImage(
                contentFilter: filter,
                configuration: config
            )
        } catch {
            if Self.isScreenCapturePermissionError(error) {
                throw DaemonRpcError.screenCaptureMissing(detail: error.localizedDescription)
            }
            throw DaemonRpcError.windowMinimizedOrOffscreen(
                windowInfo.window_id,
                detail: error.localizedDescription
            )
        }

        let actualSize = IntSizeDTO(width: cgImage.width, height: cgImage.height)
        guard let jpegData = Self.encodeJPEG(image: cgImage, quality: jpegQuality) else {
            throw DaemonRpcError.internalError("Failed to encode window CGImage to JPEG.")
        }

        switch mode {
        case .none:
            return (nil, actualSize)

        case .inline:
            let b64 = jpegData.base64EncodedString()
            let dto = ScreenshotDTO(
                mode: "inline",
                mimeType: "image/jpeg",
                widthPx: actualSize.width,
                heightPx: actualSize.height,
                path: nil,
                base64Data: b64
            )
            return (dto, actualSize)

        case .file:
            try FileManager.default.createDirectory(
                at: cacheDir,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            pruneCacheDirectory(cacheDir)
            let filename = "win_\(windowInfo.window_id)_\(snapshotId).jpg"
            let fileURL = cacheDir.appendingPathComponent(filename)
            try jpegData.write(to: fileURL, options: [.atomic])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)

            let dto = ScreenshotDTO(
                mode: "file",
                mimeType: "image/jpeg",
                widthPx: actualSize.width,
                heightPx: actualSize.height,
                path: fileURL.path,
                base64Data: nil
            )
            return (dto, actualSize)
        }
    }

    private static func isScreenCapturePermissionError(_ error: Error) -> Bool {
        let nsErr = error as NSError
        if nsErr.domain == SCStreamErrorDomain && nsErr.code == SCStreamError.userDeclined.rawValue {
            return true
        }
        let desc = nsErr.localizedDescription.lowercased()
        return desc.contains("declined") || desc.contains("permission") || desc.contains("not authorized")
    }

    private static func encodeJPEG(image: CGImage, quality: Double) -> Data? {
        guard let mutableData = CFDataCreateMutable(nil, 0) else {
            return nil
        }
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        let options: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: quality
        ]
        CGImageDestinationAddImage(destination, image, options as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            return nil
        }
        return mutableData as Data
    }

    private func pruneCacheDirectory(_ dir: URL) {
        let fm = FileManager.default
        guard let urls = try? fm.contentsOfDirectory(
            at: dir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }

        let cutoff = Date().addingTimeInterval(-maxCacheAgeSeconds)
        var remaining: [(url: URL, date: Date)] = []

        for url in urls {
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
            if mtime < cutoff {
                try? fm.removeItem(at: url)
            } else {
                remaining.append((url, mtime))
            }
        }

        if remaining.count >= maxCachedFiles {
            remaining.sort { $0.date < $1.date }
            let toDeleteCount = remaining.count - maxCachedFiles + 1
            for item in remaining.prefix(max(0, toDeleteCount)) {
                try? fm.removeItem(at: item.url)
            }
        }
    }
}
