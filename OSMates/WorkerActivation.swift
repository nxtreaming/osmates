import AppKit

// A machine's window belongs to its worker (ADR-0005). OSMates passes activation on, and the worker shows its
// window when it becomes active; the system may refuse, and a click on the worker's Dock icon still shows it.
enum WorkerActivation {
    static func show(worker: Int32) {
        guard let application = NSRunningApplication(processIdentifier: worker) else { return }
        NSApp.yieldActivation(to: application)
        application.activate(from: .current)
    }
}
