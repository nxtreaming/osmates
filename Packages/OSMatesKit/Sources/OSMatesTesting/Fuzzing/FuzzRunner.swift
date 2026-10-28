import CryptoKit
import Darwin
import Foundation
import Synchronization

// What a failed child left: the input it ran last, why it ended, and the end of its standard error.
public struct FuzzFinding: Sendable {
    public enum Kind: String, Sendable {
        case crashed, slow, allocation
    }

    public var target: String
    public var kind: Kind
    public var input: [UInt8]
    // `crash-<12 hex digits of SHA-256>`, the name it takes in the corpus once it is fixed.
    public var name: String
    public var standardError: [UInt8]
    // The copy under OSMATES_FUZZ_OUTPUT, or the child's own file.
    public var file: URL
    public var issue: String
}

public enum FuzzRunner {
    static let standardErrorTail = 64 << 10
    static let issueInputLimit = 4 << 10

    // The child of an exit test: replays the corpus and mutates, or hands the target to libFuzzer.
    public static func run(_ target: FuzzTarget, _ campaign: FuzzCampaign) {
        let errors = open(campaign.standardError, O_WRONLY | O_CREAT | O_TRUNC, 0o644)
        if errors >= 0 {
            dup2(errors, STDERR_FILENO)
            close(errors)
        }
        let session = FuzzSession(target: target, campaign: campaign)
        onThreadOfItsOwn { session.fuzz() }
    }

    // One input in the test process, as OSMATES_FUZZ_REPLAY asks, under `make fuzz`'s limit for one input.
    public static func replay(_ target: FuzzTarget, file: URL) throws {
        let bytes = [UInt8](try Data(contentsOf: file))
        let watchdog = FuzzWatchdog(
            target: target.name, seconds: FuzzCampaign.inputSeconds(of: target, fuzzing: true), marker: nil)
        watchdog.start()
        defer { watchdog.stop() }
        onThreadOfItsOwn { watchdog.time { autoreleasepool { bytes.withUnsafeBytes { target.run($0) } } } }
    }

    // AddressSanitizer knows a thread it saw start, and shows where a trap on it was; a large stack too.
    static func onThreadOfItsOwn(_ body: @escaping @Sendable () -> Void) {
        let done = DispatchSemaphore(value: 0)
        let thread = Thread {
            body()
            done.signal()
        }
        thread.stackSize = 64 << 20
        thread.start()
        done.wait()
    }

    // The parent, once the child did not exit with success.
    public static func finding(of campaign: FuzzCampaign) throws -> FuzzFinding {
        let manager = FileManager.default
        let work = URL(filePath: campaign.work)
        let artifacts = ((try? manager.contentsOfDirectory(atPath: campaign.work)) ?? []).sorted()
        let artifact = artifacts.first { name in
            ["crash-", "oom-", "leak-", "slow-unit-"].contains { name.hasPrefix($0) }
        }
        let inputFile = artifact.map { work.appending(path: $0) } ?? URL(filePath: campaign.current)
        let input = (try? Data(contentsOf: inputFile)).map { [UInt8]($0) } ?? []
        let errors = (try? Data(contentsOf: URL(filePath: campaign.standardError))).map { [UInt8]($0) } ?? []
        let tail = Array(errors.suffix(standardErrorTail))
        let text = String(decoding: tail, as: UTF8.self)
        let kind: FuzzFinding.Kind
        if artifact?.hasPrefix("slow-unit-") == true || manager.fileExists(atPath: campaign.slowMarker) {
            kind = .slow
        } else if artifact?.hasPrefix("oom-") == true || text.contains("allocation-size-too-big")
            || text.contains("out-of-memory (malloc(")
        {
            kind = .allocation
        } else {
            kind = .crashed
        }
        let digest = SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
        let name = "crash-" + digest.prefix(12)
        // Under OSMATES_FUZZ_OUTPUT the input and all of standard error move there; otherwise the child's folder stays.
        var file = URL(filePath: campaign.current)
        if let findings = campaign.findings {
            let folder = URL(filePath: findings, directoryHint: .isDirectory)
            try manager.createDirectory(at: folder, withIntermediateDirectories: true)
            file = folder.appending(path: name)
            try Data(input).write(to: file)
            try Data(errors).write(to: folder.appending(path: name + ".stderr.txt"))
            removeWork(of: campaign)
        } else if inputFile != file {
            try Data(input).write(to: file)
        }
        var lines = [
            "\(campaign.target): \(kind.rawValue) on an input of \(input.count) bytes, seed \(campaign.seed).",
            "Run it again in the test process: OSMATES_FUZZ_REPLAY=\(campaign.target):\(file.path) "
                + "SWIFT_BACKTRACE=enable=yes swift test --package-path Packages/OSMatesKit --filter FuzzTests/replays",
            "Once fixed, the input joins the corpus as Packages/OSMatesKit/Fuzz/\(campaign.target)/\(name).",
        ]
        lines += telling(text)
        if input.count <= issueInputLimit {
            lines.append("Input (base64): " + Data(input).base64EncodedString())
        }
        return FuzzFinding(
            target: campaign.target, kind: kind, input: input, name: name, standardError: tail, file: file,
            issue: lines.joined(separator: "\n"))
    }

    // What the child said of its run: the harness's lines and libFuzzer's module, final state and counts.
    public static func summary(of campaign: FuzzCampaign) -> [String] {
        let errors = (try? Data(contentsOf: URL(filePath: campaign.standardError))) ?? Data()
        return String(decoding: errors, as: UTF8.self).split(separator: "\n").map(String.init).filter { line in
            line.hasPrefix("osmates-fuzz:") || line.hasPrefix("INFO: Loaded") || line.contains("DONE")
                || line.hasPrefix("stat::number_of_executed_units") || line.hasPrefix("stat::average_exec_per_sec")
        }
    }

    public static func removeWork(of campaign: FuzzCampaign) {
        try? FileManager.default.removeItem(atPath: campaign.work)
    }

    // Unbuffered, so that the line is out before a crash.
    static func say(_ line: String) {
        let text = Array((line + "\n").utf8)
        _ = text.withUnsafeBytes { write(STDERR_FILENO, $0.baseAddress, $0.count) }
    }

    // The lines that say where it failed: the fatal error or runtime failure, sanitizer summaries, and the first frames
    // with a source line.
    private static func telling(_ text: String) -> [String] {
        var lines: [String] = []
        var frames = 0
        for line in text.split(separator: "\n").map(String.init) {
            if ["Fatal error", "runtime failure", "SUMMARY:", "ERROR: AddressSanitizer", "osmates-fuzz:"].contains(
                where: line.contains)
            {
                lines.append(line)
            } else if frames < 4, line.contains(".swift:"), line.contains(" in ") || line.contains(" at /") {
                lines.append(line)
                frames += 1
            }
        }
        return Array(lines.prefix(12))
    }
}

// The child's state: the target, the file that holds the input it runs, and the watchdog over that input.
final class FuzzSession: Sendable {
    let target: FuzzTarget
    let campaign: FuzzCampaign
    private let current: Int32
    private let watchdog: FuzzWatchdog

    init(target: FuzzTarget, campaign: FuzzCampaign) {
        self.target = target
        self.campaign = campaign
        current = open(campaign.current, O_RDWR | O_CREAT | O_TRUNC, 0o644)
        watchdog = FuzzWatchdog(target: target.name, seconds: campaign.inputSeconds, marker: campaign.slowMarker)
    }

    deinit {
        close(current)
    }

    func fuzz() {
        watchdog.start()
        switch campaign.engine {
        case .libfuzzer: LibFuzzerDriver.run(self)
        case .own: mutate()
        }
    }

    // On disk before it runs, so that the input outlives a crash. What Foundation autoreleases goes with the input: the
    // thread's own pool is never drained.
    func one(_ bytes: UnsafeRawBufferPointer) {
        if let base = bytes.baseAddress {
            _ = pwrite(current, base, bytes.count, 0)
        }
        ftruncate(current, off_t(bytes.count))
        watchdog.time { autoreleasepool { target.run(bytes) } }
    }

    // The corpus in order, then mutations of it, some of which join the pool the next ones start from.
    private func mutate() {
        let clock = ContinuousClock()
        let start = clock.now
        let corpus = (try? FuzzCorpus.inputs(in: URL(filePath: campaign.corpus, directoryHint: .isDirectory))) ?? []
        FuzzRunner.say("osmates-fuzz: \(target.name) seed \(campaign.seed)")
        for input in corpus {
            input.bytes.withUnsafeBytes { one($0) }
        }
        var pool = corpus.map(\.bytes)
        if pool.isEmpty { pool = target.seeds.map(\.bytes) }
        if pool.isEmpty { pool = [[]] }
        var mutator = FuzzMutator(
            seed: campaign.seed, maximumSize: target.maximumSize, words: target.words, tokens: target.tokens)
        var mutations = 0
        while campaign.mutations.map({ mutations < $0 })
            ?? (clock.now - start < .seconds(campaign.seconds ?? 0))
        {
            let input = mutator.mutate(pool[mutator.pick(pool.count)], splicing: pool[mutator.pick(pool.count)])
            input.withUnsafeBytes { one($0) }
            mutations += 1
            if mutator.pick(4) == 0 {
                if pool.count < 256 { pool.append(input) } else { pool[mutator.pick(pool.count)] = input }
            }
        }
        let seconds = String(format: "%.1f", (clock.now - start) / .seconds(1))
        FuzzRunner.say(
            "osmates-fuzz: \(target.name) ran \(corpus.count) corpus inputs and \(mutations) mutations in \(seconds) s")
    }
}

// An input that runs past `seconds` is slow: a line on standard error, the marker for the parent when there is one,
// then abort. libFuzzer's own limit never fires here (LibFuzzerDriver), so this is the limit for both engines.
final class FuzzWatchdog: Sendable {
    let target: String
    let seconds: Int
    let marker: String?
    // Nanoseconds of uptime when the running input started, 0 between inputs.
    private let started = Atomic<UInt64>(0)
    private let stopped = Atomic(false)

    init(target: String, seconds: Int, marker: String?) {
        self.target = target
        self.seconds = seconds
        self.marker = marker
    }

    func start() {
        let limit = UInt64(seconds) * 1_000_000_000
        let thread = Thread { [self] in
            while !stopped.load(ordering: .acquiring) {
                usleep(100_000)
                let start = started.load(ordering: .acquiring)
                guard start != 0, clock_gettime_nsec_np(CLOCK_UPTIME_RAW) &- start > limit else { continue }
                if let marker {
                    FileManager.default.createFile(atPath: marker, contents: Data())
                }
                FuzzRunner.say("osmates-fuzz: \(target) ran one input for over \(seconds) s")
                abort()
            }
        }
        thread.start()
    }

    func stop() {
        stopped.store(true, ordering: .releasing)
    }

    func time(_ body: () -> Void) {
        started.store(clock_gettime_nsec_np(CLOCK_UPTIME_RAW), ordering: .releasing)
        body()
        started.store(0, ordering: .releasing)
    }
}
