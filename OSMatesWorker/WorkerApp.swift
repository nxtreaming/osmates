import AppKit

/// Entry point of the worker app. One instance runs one virtual machine; `osmatesd` launches it with
/// `--machine <identifier>` (ADR-0005).
///
/// `main` stays synchronous: the virtual machine runs on the main queue, which `NSApplication.run()` drains.
@main
enum WorkerApp {
    static func main() {
        let application = NSApplication.shared
        let delegate = WorkerAppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}
