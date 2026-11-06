import Darwin
import Foundation
import OSMatesPlatform

// Ends a stand-in tool that wrote its pid to `marker` without relying on the code under test: past `bound` it kills the
// tool and `overran()` says so, and `end()` kills one the test left running.
struct ToolWatchdog: Sendable {
    let marker: URL
    private let watch: Task<Bool, Never>

    init(bound: Duration) {
        let marker = FileManager.default.temporaryDirectory.appending(path: "osmates-tool-\(UUID().uuidString).pid")
        self.marker = marker
        watch = Task {
            guard (try? await Task.sleep(for: bound)) != nil else { return false }
            Self.kill(marker)
            return true
        }
    }

    var pid: Int32? { Self.pid(in: marker) }

    static func pid(in marker: URL) -> Int32? {
        (try? String(contentsOf: marker, encoding: .utf8)).flatMap {
            Int32($0.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }

    func overran() async -> Bool {
        watch.cancel()
        return await watch.value
    }

    func end() {
        watch.cancel()
        Self.kill(marker)
        try? FileManager.default.removeItem(at: marker)
    }

    // Only a child of this process: an ended tool's pid may be another process's by now.
    private static func kill(_ marker: URL) {
        let processes = SystemProcessMonitor()
        guard let pid = pid(in: marker), let tool = processes.owner(pid),
            processes.parent(of: tool)?.processIdentifier == getpid()
        else { return }
        Darwin.kill(pid, SIGKILL)
    }
}
