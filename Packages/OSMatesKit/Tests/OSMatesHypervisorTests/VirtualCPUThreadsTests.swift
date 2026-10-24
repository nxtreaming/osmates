import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

@Suite(.timeLimit(.minutes(1))) struct VirtualCPUThreadsTests {
    final class Log: Sendable {
        private let entries = Mutex<[String]>([])

        func append(_ entry: String) {
            entries.withLock { $0.append(entry) }
        }

        var creations: [String] {
            entries.withLock { $0.filter { !$0.contains("runs") } }
        }

        var runs: Set<String> {
            entries.withLock { Set($0.filter { $0.contains("runs") }) }
        }
    }

    struct Refused: Error {}

    // Says which thread creates and runs it; `run` lasts until `finish` is signalled.
    final class CPU: ThreadedCPU, Sendable {
        let index: Int
        let finish = DispatchSemaphore(value: 0)
        private let log: Log
        private let creationTime: TimeInterval
        private let refuses: Bool

        init(index: Int, log: Log, creationTime: TimeInterval = 0, refuses: Bool = false) {
            self.index = index
            self.log = log
            self.creationTime = creationTime
            self.refuses = refuses
        }

        func create() throws {
            log.append("\(index) creates on \(Thread.current.name ?? "")")
            Thread.sleep(forTimeInterval: creationTime)
            if refuses { throw Refused() }
            log.append("\(index) created")
        }

        func run() {
            log.append("\(index) runs on \(Thread.current.name ?? "")")
            finish.wait()
        }
    }

    // ADR-0064: Hypervisor.framework keeps the GIC's redistributors in its data in the vCPUs' creation order, so a slow
    // creation must not let the next vCPU be created first.
    @Test func createsTheVCPUsOneAtATimeInIndexOrder() throws {
        let log = Log()
        let cpus = [2, 0, 3, 1].map { CPU(index: $0, log: log, creationTime: $0 == 0 ? 0.05 : 0) }
        let threads = DispatchGroup()

        try VirtualCPUThreads.start(cpus, qualityOfService: .default, running: threads)
        for cpu in cpus {
            cpu.finish.signal()
        }

        #expect(threads.wait(timeout: .now() + 10) == .success)
        #expect(log.creations == (0..<4).flatMap { ["\($0) creates on vCPU \($0)", "\($0) created"] })
        #expect(log.runs == Set((0..<4).map { "\($0) runs on vCPU \($0)" }))
    }

    @Test func createsNoVCPUAfterOneFails() throws {
        let log = Log()
        let cpus = (0..<3).map { CPU(index: $0, log: log, refuses: $0 == 1) }
        let threads = DispatchGroup()

        #expect(throws: Refused.self) {
            try VirtualCPUThreads.start(cpus, qualityOfService: .default, running: threads)
        }
        cpus[0].finish.signal()

        #expect(threads.wait(timeout: .now() + 10) == .success)
        #expect(log.creations == ["0 creates on vCPU 0", "0 created", "1 creates on vCPU 1"])
        #expect(log.runs == ["0 runs on vCPU 0"])
    }
}
