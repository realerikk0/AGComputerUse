import AGComputerUseCore
import AppKit
import Darwin
import Foundation

@main
@MainActor
struct AGComputerUseDaemonMain {
    private static var retainedRuntime: DaemonRuntime?

    static func main() {
        // Optional CLI fast-check flag (`--version`) for packaging verification
        if CommandLine.arguments.contains("--version") {
            print("AGComputerUseDaemon \(DaemonConstants.version)")
            Darwin.exit(DaemonExitCode.clean)
        }

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)

        let runtime = DaemonRuntime()
        if let earlyExitCode = runtime.start() {
            Darwin.exit(earlyExitCode)
        }
        Self.retainedRuntime = runtime

        app.run()
    }
}
