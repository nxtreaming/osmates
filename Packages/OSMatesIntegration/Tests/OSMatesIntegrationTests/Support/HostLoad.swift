import Foundation
import Synchronization

// A busy thread at the default QoS for every processor of the Mac, as builds and other work keep it, until `stop`.
final class HostLoad: Sendable {
    static let threads = ProcessInfo.processInfo.activeProcessorCount

    private let isRunning = Atomic(true)
    private let finished = DispatchGroup()

    init() {
        for index in 0..<Self.threads {
            finished.enter()
            let thread = Thread { [self] in
                while isRunning.load(ordering: .relaxed) {}
                finished.leave()
            }
            thread.name = "Host load \(index)"
            thread.start()
        }
    }

    func stop() {
        isRunning.store(false, ordering: .relaxed)
        finished.wait()
    }

    static func during<T>(_ body: () throws -> T) rethrows -> T {
        let load = HostLoad()
        defer { load.stop() }
        return try body()
    }
}
