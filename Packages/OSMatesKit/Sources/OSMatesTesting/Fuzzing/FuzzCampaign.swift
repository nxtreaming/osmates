import Foundation

// One target's run in an exit test's child, as the parent sets it up from `make test`'s or `make fuzz`'s environment
// (ADR-0103).
public struct FuzzCampaign: Codable, Sendable {
    public enum Engine: String, Codable, Sendable {
        // The harness's seeded mutation.
        case own
        // libFuzzer, linked into `make fuzz`'s build.
        case libfuzzer
    }

    public var target: String
    public var engine: Engine
    public var corpus: String
    // The campaign's own folder: the current input, standard error, the slow marker, libFuzzer's corpus and artifacts.
    public var work: String
    public var findings: String?
    public var seed: UInt64
    // A fixed count of mutations after the corpus, or a time to fuzz for.
    public var mutations: Int?
    public var seconds: Int?
    public var inputSeconds: Int

    public var current: String { work + "/current" }
    public var standardError: String { work + "/stderr.txt" }
    public var slowMarker: String { work + "/slow" }

    // `make test`'s limit for one input, and `make fuzz`'s.
    public static let testInputSeconds = 5
    public static let fuzzInputSeconds = 10

    // Nil when OSMATES_FUZZ_TARGETS names other targets. Without OSMATES_FUZZ_SECONDS, `make test`'s fixed count from
    // a seed of the target's name.
    public static func make(
        for target: FuzzTarget, environment: [String: String] = ProcessInfo.processInfo.environment,
        corpus: URL? = nil
    ) throws -> FuzzCampaign? {
        let named = (environment["OSMATES_FUZZ_TARGETS"] ?? "").split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces)
        }
        guard named.isEmpty || named.contains(target.name) else { return nil }
        let work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-fuzz-\(target.name)-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
        let seconds = environment["OSMATES_FUZZ_SECONDS"].flatMap { Int($0) }
        let seed =
            environment["OSMATES_FUZZ_SEED"].flatMap { UInt64($0) }
            ?? (seconds == nil ? fnv1a(target.name) : UInt64.random(in: 1...UInt64.max))
        let findings = environment["OSMATES_FUZZ_OUTPUT"].map { $0 + "/findings/" + target.name }
        return FuzzCampaign(
            target: target.name, engine: environment["OSMATES_FUZZ_ENGINE"] == "libfuzzer" ? .libfuzzer : .own,
            corpus: (corpus ?? FuzzCorpus.folder(of: target.name)).path, work: work.path, findings: findings,
            seed: seed, mutations: seconds == nil ? target.testMutations : nil, seconds: seconds,
            inputSeconds: inputSeconds(of: target, fuzzing: seconds != nil))
    }

    // The target's own limit for one input, else `make fuzz`'s or `make test`'s.
    static func inputSeconds(of target: FuzzTarget, fuzzing: Bool) -> Int {
        target.inputLimit.map { Int(($0 / .seconds(1)).rounded(.up)) }
            ?? (fuzzing ? fuzzInputSeconds : testInputSeconds)
    }

    // FNV-1a, so that a target's `make test` mutations are the same on every Mac.
    public static func fnv1a(_ text: String) -> UInt64 {
        text.utf8.reduce(0xCBF2_9CE4_8422_2325) { ($0 ^ UInt64($1)) &* 0x100_0000_01B3 }
    }

    // OSMATES_FUZZ_REPLAY=<target>:<file>: that input, in the test process.
    public static var replay: (target: String, file: URL)? {
        guard let value = ProcessInfo.processInfo.environment["OSMATES_FUZZ_REPLAY"],
            let colon = value.firstIndex(of: ":")
        else { return nil }
        return (String(value[..<colon]), URL(filePath: String(value[value.index(after: colon)...])))
    }

    // OSMATES_FUZZ_WRITE_SEEDS=1: the targets' seeds written again into the corpus, once their encoding changed.
    public static var writesSeeds: Bool {
        ProcessInfo.processInfo.environment["OSMATES_FUZZ_WRITE_SEEDS"] == "1"
    }

    // Children of the test process at once: OSMATES_FUZZ_JOBS, 4 by default.
    public static let slots = FuzzSlots(
        permits: ProcessInfo.processInfo.environment["OSMATES_FUZZ_JOBS"].flatMap { Int($0) }.map { max(1, $0) } ?? 4)

    // A watchdog over the test case of one of a module's targets, which waits for a slot behind the module's others,
    // as each module's tests run in a process of their own: rounds of its targets a slot at a time, each the budget and
    // a margin.
    public static func timeLimitMinutes(of names: [String]) -> Int {
        let environment = ProcessInfo.processInfo.environment
        let named = Set((environment["OSMATES_FUZZ_TARGETS"] ?? "").split(separator: ",").map(String.init))
        let targets = named.isEmpty ? names.count : names.count(where: named.contains)
        let jobs = environment["OSMATES_FUZZ_JOBS"].flatMap { Int($0) }.map { max(1, $0) } ?? 4
        let budget = environment["OSMATES_FUZZ_SECONDS"].flatMap { Int($0) }.map { $0 + 120 } ?? 180
        let rounds = (targets + jobs - 1) / jobs + 1
        return max(2, (rounds * budget + 59) / 60)
    }
}

// Permits for the children that run at once, taken before a child starts.
public actor FuzzSlots {
    private var free: Int
    private var waiting: [CheckedContinuation<Void, Never>] = []

    public init(permits: Int) {
        free = permits
    }

    public func run<T: Sendable>(_ body: @Sendable () async throws -> T) async rethrows -> T {
        if free > 0 {
            free -= 1
        } else {
            await withCheckedContinuation { waiting.append($0) }
        }
        defer {
            if waiting.isEmpty {
                free += 1
            } else {
                waiting.removeFirst().resume()
            }
        }
        return try await body()
    }
}
