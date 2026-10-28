import CoreGraphics
import Darwin
import Foundation
import Synchronization

// Pushes a running machine's memory out to the compressor and swap the way a Mac short of memory does, without
// swamping the Mac: within a budget from vm_stat, for 2 minutes at most, and never past warning pressure for long
// (FX-20, ADR-0073). Only while nobody uses the Mac.
struct HostMemorySqueeze {
    static let gibibyte: UInt64 = 1 << 30
    static let target: UInt64 = 3 * gibibyte
    static let step = 256 << 20
    static let longest = Duration.seconds(120)
    static let warningLimit = Duration.seconds(10)
    static let budgetCap: UInt64 = 16 * gibibyte
    static let headroom: UInt64 = 2 * gibibyte
    static let smallestBudget: UInt64 = 5 * gibibyte

    struct Outcome: Codable, Sendable {
        var pushedOut: UInt64
        var budget: UInt64
        var allocated: UInt64
        var seconds: Double
        var secondsUnderPressure: Double
        var warnings: Int
        var criticals: Int
        var swapUsedDelta: Int64
        var compressorPagesDelta: Int64
        var ended: String
    }

    // vm_stat's counts, in pages, and its page size.
    struct PageCounts {
        var pageSize: UInt64
        var counts: [String: UInt64]

        subscript(_ name: String) -> UInt64 { counts[name] ?? 0 }

        static func read() throws -> PageCounts {
            let text = try IntegrationEnvironment.run(URL(filePath: "/usr/bin/vm_stat"), [])
            let pageSize = text.firstMatch(of: /page size of ([0-9]+) bytes/).flatMap { UInt64($0.1) } ?? 16384
            var counts: [String: UInt64] = [:]
            for line in text.split(separator: "\n") {
                guard let match = line.firstMatch(of: /^"?([^":]+)"?:\s+([0-9]+)\.?$/), let value = UInt64(match.2)
                else { continue }
                counts[String(match.1)] = value
            }
            return PageCounts(pageSize: pageSize, counts: counts)
        }
    }

    // What the Mac can give without taking from anyone's working memory: free, inactive, speculative and purgeable
    // pages, less 2 GiB, at most 16 GiB.
    static func budget() throws -> UInt64 {
        let pages = try PageCounts.read()
        let spare =
            (pages["Pages free"] + pages["Pages inactive"] + pages["Pages speculative"] + pages["Pages purgeable"])
            * pages.pageSize
        return min(spare > headroom ? spare - headroom : 0, budgetCap)
    }

    static func swapUsed() throws -> UInt64 {
        let text = try IntegrationEnvironment.run(URL(filePath: "/usr/sbin/sysctl"), ["-n", "vm.swapusage"])
        guard let match = text.firstMatch(of: /used = ([0-9.]+)M/), let megabytes = Double(match.1) else { return 0 }
        return UInt64(megabytes * 1_048_576)
    }

    // The process that runs a Virtualization.framework machine holds its disk image open.
    static func machineProcess(holding disk: URL) throws -> Int32 {
        let pids = try IntegrationEnvironment.run(URL(filePath: "/usr/sbin/lsof"), ["-t", disk.path])
            .split(separator: "\n").compactMap { Int32($0) }
        for pid in pids {
            let name = try IntegrationEnvironment.run(URL(filePath: "/bin/ps"), ["-o", "comm=", "-p", "\(pid)"])
            if name.trimmingCharacters(in: .whitespacesAndNewlines).hasSuffix("com.apple.Virtualization.VirtualMachine")
            {
                return pid
            }
        }
        throw CommandFailure(command: "lsof -t \(disk.path)", output: "no Virtualization process among \(pids)")
    }

    // The process's compressed and swapped memory: footprint's swapped column, summed over its categories.
    static func pushedOut(of pid: Int32) throws -> UInt64 {
        let json = FileManager.default.temporaryDirectory.appending(path: "osmates-footprint-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: json) }
        let text = try IntegrationEnvironment.run(
            URL(filePath: "/usr/bin/footprint"), ["--swapped", "-f", "bytes", "-p", "\(pid)", "-j", json.path])
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: json))
        guard let processes = (object as? [String: Any])?["processes"] as? [[String: Any]],
            let categories = processes.first?["categories"] as? [String: [String: Any]]
        else { throw CommandFailure(command: "footprint --swapped -j", output: text) }
        return categories.values.reduce(0) { $0 + ((($1["swapped"] as? NSNumber)?.uint64Value) ?? 0) }
    }

    // The ledger Activity Monitor and footprint(1) show (ADR-0097).
    static func physicalFootprint(of pid: Int32) throws -> UInt64 {
        var information = rusage_info_v6()
        let result = withUnsafeMutablePointer(to: &information) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V6, $0) }
        }
        guard result == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EPERM) }
        return information.ri_phys_footprint
    }

    // Seconds since the last keyboard, mouse or trackpad event, read only.
    static var idleSeconds: Double {
        // kCGAnyInputEventType, ~0, which Swift does not import; without it the Mac never counts as idle.
        guard let anyInput = CGEventType(rawValue: ~0) else { return 0 }
        return CGEventSource.secondsSinceLastEventType(.hidSystemState, eventType: anyInput)
    }

    // The Mac's memory pressure as dispatch reports it.
    final class Pressure: Sendable {
        private let state = Mutex((level: 0, lastEvent: ContinuousClock.Instant?.none, warnings: 0, criticals: 0))
        private let source: DispatchSourceMemoryPressure

        init() {
            source = DispatchSource.makeMemoryPressureSource(
                eventMask: [.normal, .warning, .critical], queue: DispatchQueue(label: "com.osmates.tests.pressure"))
            source.setEventHandler { [weak self] in self?.note() }
            source.resume()
        }

        private func note() {
            let event = source.data
            state.withLock { state in
                state.lastEvent = .now
                if event.contains(.critical) {
                    state.level = 2
                    state.criticals += 1
                } else if event.contains(.warning) {
                    state.level = 1
                    state.warnings += 1
                } else {
                    state.level = 0
                }
            }
        }

        deinit {
            source.cancel()
        }

        var level: Int { state.withLock { $0.level } }
        var lastEvent: ContinuousClock.Instant? { state.withLock { $0.lastEvent } }
        var counts: (warnings: Int, criticals: Int) { state.withLock { ($0.warnings, $0.criticals) } }
    }

    // Nobody has used the Mac for `idle`, nothing pressed its memory for 2 minutes, and the budget is 5 GiB or more;
    // false after `limit` without that.
    static func waitForCalm(idle: Double, within limit: Duration, pressure: Pressure) async throws -> Bool {
        let deadline = ContinuousClock.now + limit
        while ContinuousClock.now < deadline {
            let quiet = pressure.lastEvent.map { ContinuousClock.now - $0 >= .seconds(120) } ?? true
            if idleSeconds >= idle, quiet, pressure.level == 0, try budget() >= smallestBudget {
                return true
            }
            try await Task.sleep(for: .seconds(10))
        }
        return false
    }

    // Allocates and fills memory 256 MiB at a time until the machine's process has `goal` pushed out, then frees it
    // all; stops early at the budget, after 2 minutes, after 10 s of warning pressure or at critical pressure.
    static func squeeze(_ pid: Int32, pressure: Pressure, until goal: UInt64 = target) throws -> Outcome {
        let budget = try budget()
        let swapBefore = try swapUsed()
        let compressorBefore = try PageCounts.read()["Pages occupied by compressor"]
        let (warningsBefore, criticalsBefore) = pressure.counts
        var regions: [UnsafeMutableRawPointer] = []
        defer {
            for region in regions {
                munmap(region, step)
            }
        }
        let clock = ContinuousClock()
        let start = clock.now
        var warnedSince: ContinuousClock.Instant?
        var underPressure = Duration.zero
        var lastCheck = start
        var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
        var pushed = try pushedOut(of: pid)
        var ended = "pushed out \(goal) bytes"
        while pushed < goal {
            if UInt64(regions.count + 1) * UInt64(step) > budget {
                ended = "the budget"
                break
            }
            if clock.now - start >= longest {
                ended = "2 minutes"
                break
            }
            let level = pressure.level
            if level >= 2 {
                ended = "critical pressure"
                break
            }
            if level == 1 {
                warnedSince = warnedSince ?? clock.now
                if clock.now - (warnedSince ?? clock.now) >= warningLimit {
                    ended = "10 s of warning pressure"
                    break
                }
            } else {
                warnedSince = nil
            }
            if level > 0 {
                underPressure += clock.now - lastCheck
            }
            lastCheck = clock.now
            guard let region = mmap(nil, step, PROT_READ | PROT_WRITE, MAP_ANON | MAP_PRIVATE, -1, 0),
                region != MAP_FAILED
            else {
                ended = "mmap failed"
                break
            }
            regions.append(region)
            // xorshift64: random words that the compressor cannot shrink.
            let words = region.bindMemory(to: UInt64.self, capacity: step / 8)
            for index in 0..<(step / 8) {
                seed ^= seed << 13
                seed ^= seed >> 7
                seed ^= seed << 17
                words[index] = seed
            }
            pushed = try pushedOut(of: pid)
        }
        let (warnings, criticals) = pressure.counts
        return Outcome(
            pushedOut: pushed, budget: budget, allocated: UInt64(regions.count * step),
            seconds: (clock.now - start) / .seconds(1), secondsUnderPressure: underPressure / .seconds(1),
            warnings: warnings - warningsBefore, criticals: criticals - criticalsBefore,
            swapUsedDelta: Int64(try swapUsed()) - Int64(swapBefore),
            compressorPagesDelta: Int64(try PageCounts.read()["Pages occupied by compressor"])
                - Int64(compressorBefore), ended: ended)
    }
}
