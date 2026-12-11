import Darwin
import Foundation
import Testing
import os

// man log does not document the ndjson keys: an object this cannot decode fails the test with its text.
final class SignpostStream: @unchecked Sendable {
    struct Signpost: Decodable {
        var signpostType: String
        var signpostID: UInt64
        var signpostName: String
        var processID: Int32
        var processImagePath: String
        var machTimestamp: UInt64
        var eventMessage: String?

        var process: String { URL(filePath: processImagePath).lastPathComponent }
    }

    struct Interval: CustomStringConvertible {
        var process: String
        var processID: Int32
        var phase: String
        // The name the begin carried: a request's, an action's or a tool's.
        var message: String
        var begin: UInt64
        var end: UInt64

        var milliseconds: Double { Double(end - begin) / 1_000_000 }
        var description: String { "\(process) \(phase) \(message) \(String(format: "%.2f", milliseconds)) ms" }

        func contains(_ other: Interval) -> Bool {
            begin <= other.begin && other.end <= end
        }
    }

    private struct Kind: Decodable {
        var eventType: String?
    }

    struct Failure: Error, CustomStringConvertible {
        var description: String
    }

    static let subsystem = "com.osmates.OSMates"
    static let category = "input-path"
    private static let signposter = OSSignposter(subsystem: subsystem, category: category)

    let file: URL
    private let process = Process()

    init(into file: URL) throws {
        self.file = file
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        FileManager.default.createFile(atPath: file.path, contents: nil)
        process.executableURL = URL(filePath: "/usr/bin/log")
        process.arguments = [
            "stream", "--signpost", "--style", "ndjson", "--predicate",
            "subsystem == \"\(Self.subsystem)\" AND category == \"\(Self.category)\"",
        ]
        let output = try FileHandle(forWritingTo: file)
        process.standardOutput = output
        process.standardError = output
        try process.run()
    }

    // The stream reads a signpost of this process before the test counts on it.
    func waitUntilLive() async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let ready = mark("ready")
            try await Task.sleep(for: .milliseconds(200))
            if try signposts().contains(where: { $0.signpostName == "ready" && $0.signpostID == ready }) { return }
        }
        let printed = (try? Data(contentsOf: file)).map { String(decoding: $0.prefix(500), as: UTF8.self) } ?? ""
        throw Failure(
            description:
                "log stream showed no signpost of the test's own within 10 seconds; it needs an administrator: "
                + printed)
    }

    @discardableResult
    func mark(_ name: StaticString) -> UInt64 {
        let id = Self.signposter.makeSignpostID()
        Self.signposter.emitEvent(name, id: id)
        return id.rawValue
    }

    // SIGINT ends the stream after it wrote what it had.
    func stop() {
        guard process.isRunning else { return }
        kill(process.processIdentifier, SIGINT)
        let deadline = ContinuousClock.now + .seconds(5)
        while process.isRunning, ContinuousClock.now < deadline {
            usleep(50_000)
        }
        if process.isRunning {
            process.terminate()
        }
    }

    // Lines that are not objects, as the first line that names the filter, and objects that are not signposts, as the
    // last count, are skipped.
    func signposts() throws -> [Signpost] {
        let decoder = JSONDecoder()
        var signposts: [Signpost] = []
        for line in try Data(contentsOf: file).split(separator: UInt8(ascii: "\n"))
        where line.first == UInt8(ascii: "{") {
            guard (try? decoder.decode(Kind.self, from: line))?.eventType == "signpostEvent" else { continue }
            do {
                signposts.append(try decoder.decode(Signpost.self, from: line))
            } catch {
                throw Failure(
                    description: "A signpost of log stream that does not decode (\(error)): "
                        + String(decoding: line.prefix(1000), as: UTF8.self))
            }
        }
        return signposts
    }

    func intervals() throws -> (closed: [Interval], open: [Signpost]) {
        struct Key: Hashable {
            var process: Int32
            var id: UInt64
            var name: String
        }
        var begins: [Key: Signpost] = [:]
        var closed: [Interval] = []
        for signpost in try signposts() {
            let key = Key(process: signpost.processID, id: signpost.signpostID, name: signpost.signpostName)
            switch signpost.signpostType {
            case "begin":
                begins[key] = signpost
            case "end":
                guard let begin = begins.removeValue(forKey: key) else { continue }
                closed.append(
                    Interval(
                        process: begin.process, processID: begin.processID, phase: begin.signpostName,
                        message: begin.eventMessage ?? "", begin: Self.nanoseconds(begin.machTimestamp),
                        end: Self.nanoseconds(signpost.machTimestamp)))
            default:
                continue
            }
        }
        return (closed.sorted { $0.begin < $1.begin }, Array(begins.values))
    }

    // When the stream recorded the mark of that ID, on the clock of the intervals.
    func time(of mark: UInt64) throws -> UInt64? {
        try signposts().first { $0.signpostID == mark && $0.signpostType == "event" }.map {
            Self.nanoseconds($0.machTimestamp)
        }
    }

    private static func nanoseconds(_ ticks: UInt64) -> UInt64 {
        var timebase = mach_timebase_info_data_t()
        mach_timebase_info(&timebase)
        let (numer, denom) = (UInt64(timebase.numer), UInt64(timebase.denom))
        return ticks / denom * numer + ticks % denom * numer / denom
    }

    static func within(_ call: Interval, _ intervals: [Interval]) -> [Interval] {
        intervals.filter { $0.processID != call.processID && call.contains($0) }
    }

    static func table(_ intervals: [Interval]) -> [String] {
        let groups = Dictionary(grouping: intervals) { "\($0.process) | \($0.phase) | \($0.message)" }
        return groups.keys.sorted().map { key in
            "\(key) | \(summary(groups[key, default: []].map(\.milliseconds)))"
        }
    }

    static func summary(_ milliseconds: [Double]) -> String {
        let sorted = milliseconds.sorted()
        guard !sorted.isEmpty else { return "n 0" }
        func percentile(_ fraction: Double) -> Double {
            sorted[min(sorted.count - 1, Int((Double(sorted.count - 1) * fraction).rounded()))]
        }
        return "n \(sorted.count) | median \(String(format: "%.2f", percentile(0.5))) | p95 "
            + String(format: "%.2f", percentile(0.95))
    }
}
