import ApplicationServices
import CoreGraphics
import Darwin
import Foundation

/// Runtime dynamic loader (`dlopen`/`dlsym`) for macOS private `SkyLight.framework`
/// and `HIServices.framework` symbols used by Tier 2 background input and exact `AXWindow` matching.
///
/// Verified on macOS 27.0.1 (Build 26A434, arm64):
/// - `GetProcessForPID` & `_AXUIElementGetWindow` reside in `HIServices.framework` (not `SkyLight.framework`).
/// - `SLSMainConnectionID`, `SLSGetWindowBounds`, `SLPSPostEventRecordTo`, `_SLPSGetFrontProcess`,
///   `_SLPSSetFrontProcessWithOptions`, and `SLEventPostToPid` reside in `SkyLight.framework`.
public final class SkyLightBridge: Sendable {
    public static let shared = SkyLightBridge()

    private typealias GetProcessForPIDFn = @convention(c) (pid_t, UnsafeMutablePointer<ProcessSerialNumber>) -> OSStatus
    private typealias AXUIElementGetWindowFn = @convention(c) (AXUIElement, UnsafeMutablePointer<CGWindowID>) -> AXError
    private typealias SLSMainConnectionIDFn = @convention(c) () -> UInt32
    private typealias SLSGetWindowBoundsFn = @convention(c) (UInt32, UInt32, UnsafeMutablePointer<CGRect>) -> CGError
    private typealias SLPSPostEventRecordToFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UnsafeMutablePointer<UInt8>) -> CGError
    private typealias SLPSGetFrontProcessFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>) -> CGError
    private typealias SLPSSetFrontProcessWithOptionsFn = @convention(c) (UnsafeMutablePointer<ProcessSerialNumber>, UInt32, UInt32) -> CGError
    /// Verified on macOS 27.0.1: `SLEventPostToPid` aliases `CGEventPostToPid` and returns `Void` (not `CGError`).
    private typealias SLEventPostToPidFn = @convention(c) (pid_t, UnsafeRawPointer) -> Void

    public let capabilities: SkyLightCapabilitiesDTO

    private let getProcessForPIDFn: GetProcessForPIDFn?
    private let axGetWindowFn: AXUIElementGetWindowFn?
    private let mainConnectionIDFn: SLSMainConnectionIDFn?
    private let getWindowBoundsFn: SLSGetWindowBoundsFn?
    private let postEventRecordToFn: SLPSPostEventRecordToFn?
    private let getFrontProcessFn: SLPSGetFrontProcessFn?
    private let setFrontProcessWithOptionsFn: SLPSSetFrontProcessWithOptionsFn?
    private let eventPostToPidFn: SLEventPostToPidFn?

    private init() {
        let skyLightPath = "/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight"
        let hiServicesPath = "/System/Library/Frameworks/ApplicationServices.framework/Frameworks/HIServices.framework/HIServices"

        let slHandle = dlopen(skyLightPath, RTLD_LAZY | RTLD_LOCAL)
        let hiHandle = dlopen(hiServicesPath, RTLD_LAZY | RTLD_LOCAL)

        func loadSym<T>(_ handle: UnsafeMutableRawPointer?, _ name: String, as type: T.Type) -> T? {
            guard let handle, let raw = dlsym(handle, name) else { return nil }
            return unsafeBitCast(raw, to: T.self)
        }

        let getPSN = loadSym(hiHandle, "GetProcessForPID", as: GetProcessForPIDFn.self)
            ?? loadSym(slHandle, "GetProcessForPID", as: GetProcessForPIDFn.self)
        let axGetWin = loadSym(hiHandle, "_AXUIElementGetWindow", as: AXUIElementGetWindowFn.self)
        let mainConn = loadSym(slHandle, "SLSMainConnectionID", as: SLSMainConnectionIDFn.self)
        let winBounds = loadSym(slHandle, "SLSGetWindowBounds", as: SLSGetWindowBoundsFn.self)
        let postRec = loadSym(slHandle, "SLPSPostEventRecordTo", as: SLPSPostEventRecordToFn.self)
        let getFront = loadSym(slHandle, "_SLPSGetFrontProcess", as: SLPSGetFrontProcessFn.self)
        let setFrontOpts = loadSym(slHandle, "_SLPSSetFrontProcessWithOptions", as: SLPSSetFrontProcessWithOptionsFn.self)
        let postPid = loadSym(slHandle, "SLEventPostToPid", as: SLEventPostToPidFn.self)

        self.getProcessForPIDFn = getPSN
        self.axGetWindowFn = axGetWin
        self.mainConnectionIDFn = mainConn
        self.getWindowBoundsFn = winBounds
        self.postEventRecordToFn = postRec
        self.getFrontProcessFn = getFront
        self.setFrontProcessWithOptionsFn = setFrontOpts
        self.eventPostToPidFn = postPid

        let connId = mainConn?() ?? 0
        self.capabilities = SkyLightCapabilitiesDTO(
            skyLightLoaded: slHandle != nil,
            hiServicesLoaded: hiHandle != nil,
            mainConnectionId: connId,
            hasGetProcessForPID: getPSN != nil,
            hasAXUIElementGetWindow: axGetWin != nil,
            hasSLSMainConnectionID: mainConn != nil,
            hasSLSGetWindowBounds: winBounds != nil,
            hasSLPSPostEventRecordTo: postRec != nil,
            hasSLPSGetFrontProcess: getFront != nil,
            hasSLPSSetFrontProcessWithOptions: setFrontOpts != nil,
            hasSLEventPostToPid: postPid != nil
        )
    }

    public func processSerialNumber(for pid: pid_t) -> ProcessSerialNumber? {
        guard let fn = getProcessForPIDFn else { return nil }
        var psn = ProcessSerialNumber(highLongOfPSN: 0, lowLongOfPSN: 0)
        let status = fn(pid, &psn)
        guard status == noErr else { return nil }
        return psn
    }

    public func windowId(for element: AXUIElement) -> CGWindowID? {
        guard let fn = axGetWindowFn else { return nil }
        var wid: CGWindowID = 0
        let err = fn(element, &wid)
        guard err == .success, wid != 0 else { return nil }
        return wid
    }

    /// Sends a synthetic WindowServer window-focus or window-unfocus event record directly
    /// to the target process (`psn`) for `windowId` WITHOUT changing the system's frontmost
    /// application, menu bar owner, window Z-order, or hardware mouse cursor.
    @discardableResult
    public func postSyntheticWindowFocus(pid: pid_t, windowId: UInt32, focused: Bool) -> Bool {
        guard let postRec = postEventRecordToFn,
              var psn = processSerialNumber(for: pid) else {
            return false
        }

        var record = [UInt8](repeating: 0, count: 0xF8)
        record[0x04] = 0xF8
        record[0x08] = focused ? 0x01 : 0x02
        record[0x3A] = 0x10
        for idx in 0x20..<0x30 {
            record[idx] = 0xFF
        }
        var widLE = windowId.littleEndian
        withUnsafeBytes(of: &widLE) { widBytes in
            for i in 0..<4 {
                record[0x3C + i] = widBytes[i]
            }
        }

        let err = postRec(&psn, &record)
        return err == .success
    }

    /// Posts a `CGEvent` directly to `pid` without moving the hardware cursor using
    /// Apple's public `CGEvent.postToPid(_:)` API (avoids unnecessary private ABI invocation).
    @discardableResult
    public func postEvent(toPid pid: pid_t, event: CGEvent) -> Bool {
        event.postToPid(pid)
        return true
    }
}
