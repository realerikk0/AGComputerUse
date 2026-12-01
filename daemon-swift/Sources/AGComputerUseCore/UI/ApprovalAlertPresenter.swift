import AppKit
import Foundation

/// Non-blocking, serialized out-of-band macOS approval prompt.
/// Uses a floating `NSPanel` instead of app-modal `NSAlert.runModal()` so:
/// 1. The `AG·CU` Menu Bar ("Pause All Automation" / "Terminate Daemon Now") remains 100% responsive.
/// 2. Concurrent `ask` requests queue strictly one-at-a-time instead of stacking overlapping modal dialogs.
/// 3. Prompts auto-dismiss on timeout (default 30s) or when the caller disconnects, preventing delayed execution.
@MainActor
public final class ApprovalAlertPresenter {
    private static let shared = ApprovalAlertPresenter()

    private var isPresenting = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    private init() {}

    public static func requestUserApproval(
        appName: String,
        bundleId: String,
        windowTitle: String,
        methodName: String,
        peerPath: String?,
        allowForeground: Bool = false,
        timeoutSeconds: TimeInterval = 30.0,
        isClientConnected: @escaping @Sendable () -> Bool = { true }
    ) async -> Bool {
        await shared.acquireTurn()
        defer { shared.releaseTurn() }

        guard isClientConnected(), !(await AutomationControlState.shared.isPaused()) else {
            return false
        }

        return await shared.presentPanel(
            appName: appName,
            bundleId: bundleId,
            windowTitle: windowTitle,
            methodName: methodName,
            peerPath: peerPath,
            allowForeground: allowForeground,
            timeoutSeconds: timeoutSeconds,
            isClientConnected: isClientConnected
        )
    }

    private func acquireTurn() async {
        if !isPresenting {
            isPresenting = true
            return
        }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    private func releaseTurn() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isPresenting = false
        }
    }

    private func presentPanel(
        appName: String,
        bundleId: String,
        windowTitle: String,
        methodName: String,
        peerPath: String?,
        allowForeground: Bool,
        timeoutSeconds: TimeInterval,
        isClientConnected: @escaping @Sendable () -> Bool
    ) async -> Bool {
        let callerDesc = peerPath ?? "Unknown local process"
        let titleDesc = windowTitle.isEmpty ? "(Untitled Window)" : windowTitle
        let heading = allowForeground
            ? "Allow AGComputerUse FOREGROUND control of \(appName)?"
            : "Allow AGComputerUse to control \(appName)?"
        let footer = allowForeground
            ? "WARNING: One-time foreground approval. This will briefly activate \(appName), move your cursor, and then restore your previous app and cursor."
            : "Approving grants background access to \(appName) for 15 minutes in this client session."
        let approveLabel = allowForeground ? "Allow Once (Foreground)" : "Allow for 15 Minutes"

        let bodyText = """
        Action: \(methodName)\(allowForeground ? " (allow_foreground=true)" : "")
        Target App: \(appName) (\(bundleId))
        Window: \(titleDesc)
        Caller: \(callerDesc)

        \(footer)
        """

        return await withCheckedContinuation { continuation in
            let session = PanelDecisionSession(continuation: continuation)

            let panel = NSPanel(
                contentRect: NSRect(x: 0, y: 0, width: 460, height: 240),
                styleMask: [.titled, .closable],
                backing: .buffered,
                defer: false
            )
            panel.title = "AGComputerUse Security Approval"
            panel.level = .floating
            panel.isFloatingPanel = true
            panel.hidesOnDeactivate = false
            panel.isReleasedWhenClosed = false
            panel.center()
            panel.delegate = session

            let contentView = NSView(frame: panel.contentLayoutRect)

            let titleField = NSTextField(wrappingLabelWithString: heading)
            titleField.font = NSFont.boldSystemFont(ofSize: 14)
            titleField.frame = NSRect(x: 20, y: 186, width: 420, height: 38)
            contentView.addSubview(titleField)

            let bodyField = NSTextField(wrappingLabelWithString: bodyText)
            bodyField.font = NSFont.systemFont(ofSize: 12)
            bodyField.frame = NSRect(x: 20, y: 60, width: 420, height: 122)
            contentView.addSubview(bodyField)

            let denyBtn = NSButton(title: "Deny", target: session, action: #selector(PanelDecisionSession.denyClicked))
            denyBtn.bezelStyle = .rounded
            denyBtn.keyEquivalent = "\u{1b}" // Escape
            denyBtn.frame = NSRect(x: 20, y: 16, width: 96, height: 32)
            contentView.addSubview(denyBtn)

            let allowBtn = NSButton(title: approveLabel, target: session, action: #selector(PanelDecisionSession.allowClicked))
            allowBtn.bezelStyle = .rounded
            allowBtn.keyEquivalent = "\r"
            allowBtn.frame = NSRect(x: 240, y: 16, width: 200, height: 32)
            contentView.addSubview(allowBtn)

            panel.contentView = contentView
            session.attach(panel: panel)

            // Watchdog task: auto-deny if timeout expires, client disconnects, or automation is paused
            session.watchdogTask = Task { @MainActor in
                let deadline = Date().addingTimeInterval(max(1.0, timeoutSeconds))
                while !Task.isCancelled && !session.isResolved {
                    let isPaused = await AutomationControlState.shared.isPaused()
                    if Date() >= deadline || !isClientConnected() || isPaused {
                        session.resolve(false)
                        break
                    }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }

            NSApp.activate()
            panel.makeKeyAndOrderFront(nil)
        }
    }
}

@MainActor
private final class PanelDecisionSession: NSObject, NSWindowDelegate {
    private var continuation: CheckedContinuation<Bool, Never>?
    private var panel: NSPanel?
    var watchdogTask: Task<Void, Never>?
    var isResolved: Bool { continuation == nil }

    init(continuation: CheckedContinuation<Bool, Never>) {
        self.continuation = continuation
        super.init()
    }

    func attach(panel: NSPanel) {
        self.panel = panel
    }

    func resolve(_ approved: Bool) {
        guard let cont = continuation else { return }
        continuation = nil
        watchdogTask?.cancel()
        watchdogTask = nil
        panel?.delegate = nil
        panel?.orderOut(nil)
        panel?.close()
        panel = nil
        cont.resume(returning: approved)
    }

    @objc func allowClicked() {
        resolve(true)
    }

    @objc func denyClicked() {
        resolve(false)
    }

    func windowWillClose(_ notification: Notification) {
        resolve(false)
    }
}
