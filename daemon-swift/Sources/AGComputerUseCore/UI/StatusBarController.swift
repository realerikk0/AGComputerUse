import AppKit
import ApplicationServices
import CoreGraphics
import Foundation

/// Thread-safe automation pause / kill-switch & active-action tracker shared between
/// `RpcRouter` and `StatusBarController`.
public actor AutomationControlState {
    public static let shared = AutomationControlState()

    private var paused: Bool = false
    private var activeActions: [(id: UUID, label: String)] = []

    public init() {}

    public func isPaused() -> Bool {
        paused
    }

    public func setPaused(_ value: Bool) {
        paused = value
    }

    public func togglePaused() -> Bool {
        paused.toggle()
        return paused
    }

    public func beginTarget(_ label: String) -> (token: UUID, currentTarget: String?, paused: Bool) {
        let token = UUID()
        activeActions.append((id: token, label: label))
        return (token, activeActions.last?.label, paused)
    }

    public func endTarget(_ token: UUID) -> (currentTarget: String?, paused: Bool) {
        activeActions.removeAll { $0.id == token }
        return (activeActions.last?.label, paused)
    }

    public func currentTarget() -> String? {
        activeActions.last?.label
    }
}

@MainActor
public final class StatusBarController: NSObject, NSMenuDelegate {
    private var statusItem: NSStatusItem?
    private let statusMenuItem = NSMenuItem(title: "Status: Idle", action: nil, keyEquivalent: "")
    private let tccAxMenuItem = NSMenuItem(title: "Accessibility: Checking…", action: #selector(openAccessibilitySettings), keyEquivalent: "")
    private let tccScreenMenuItem = NSMenuItem(title: "Screen Recording: Checking…", action: #selector(openScreenCaptureSettings), keyEquivalent: "")
    private let pauseMenuItem = NSMenuItem(title: "Pause All Automation", action: #selector(togglePause), keyEquivalent: "p")
    private let onTerminate: @Sendable () -> Void

    public init(onTerminate: @escaping @Sendable () -> Void) {
        self.onTerminate = onTerminate
        super.init()
    }

    public func install() {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        item.button?.title = "AG·CU"
        item.button?.toolTip = "AGComputerUse Background Daemon"

        let menu = NSMenu()
        menu.delegate = self
        statusMenuItem.isEnabled = false
        menu.addItem(statusMenuItem)
        menu.addItem(.separator())

        tccAxMenuItem.target = self
        tccScreenMenuItem.target = self
        menu.addItem(tccAxMenuItem)
        menu.addItem(tccScreenMenuItem)
        menu.addItem(.separator())

        pauseMenuItem.target = self
        menu.addItem(pauseMenuItem)

        let quitItem = NSMenuItem(
            title: "Terminate Daemon Now",
            action: #selector(terminateNow),
            keyEquivalent: "q"
        )
        quitItem.target = self
        menu.addItem(quitItem)

        item.menu = menu
        self.statusItem = item
        refreshPermissionsDisplay()
    }

    public func menuWillOpen(_ menu: NSMenu) {
        refreshPermissionsDisplay()
    }

    public func updateActivity(targetApp: String?, paused: Bool) {
        if paused {
            statusItem?.button?.title = "AG·CU ⏸"
            statusMenuItem.title = "Status: PAUSED"
            pauseMenuItem.title = "Resume Automation"
        } else if let app = targetApp {
            statusItem?.button?.title = "AG·CU ●"
            statusMenuItem.title = "Acting on: \(app)"
            pauseMenuItem.title = "Pause All Automation"
        } else {
            statusItem?.button?.title = "AG·CU"
            statusMenuItem.title = "Status: Idle"
            pauseMenuItem.title = "Pause All Automation"
        }
        refreshPermissionsDisplay()
    }

    public func refreshPermissionsDisplay() {
        let axOk = AXIsProcessTrusted()
        let scOk = CGPreflightScreenCaptureAccess()
        tccAxMenuItem.title = "Accessibility: \(axOk ? "Granted ✓" : "Missing — Click to Open Settings")"
        tccScreenMenuItem.title = "Screen Recording: \(scOk ? "Granted ✓" : "Missing — Click to Open Settings")"
    }

    @objc private func togglePause() {
        Task { @MainActor in
            let nowPaused = await AutomationControlState.shared.togglePaused()
            let currentTarget = await AutomationControlState.shared.currentTarget()
            self.updateActivity(targetApp: currentTarget, paused: nowPaused)
        }
    }

    @objc private func openAccessibilitySettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func openScreenCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func terminateNow() {
        onTerminate()
    }
}
