import Foundation

// A script the test matrix copies into each clone of the systems it runs on and runs there: a `.ps1`, `.cmd` or
// `.bat` file on Windows, any other on Linux and macOS with /bin/sh (ADR-0185).
public struct MatrixScript: Hashable, Sendable {
    public enum Systems: String, Hashable, Sendable {
        case windows
        case unix
    }

    // An absolute path on the Mac.
    public var path: String
    public var systems: Systems

    public init(path: String) {
        self.path = path
        systems = ["ps1", "cmd", "bat"].contains(Self.suffix(of: path)) ? .windows : .unix
    }

    public var fileName: String { URL(filePath: path).lastPathComponent }

    public func runs(on system: GuestOperatingSystem) -> Bool {
        (system == .windows) == (systems == .windows)
    }

    // RemoteSigned runs a script written on the machine itself, as this copy is, without a signature; it is Windows
    // Server's default and applies to this PowerShell alone.
    public func arguments(on system: GuestOperatingSystem) -> [String] {
        let copy = MatrixRequest.guestFolder(on: system) + fileName
        guard system == .windows else { return ["/bin/sh", copy] }
        if Self.suffix(of: path) == "ps1" {
            return [
                "powershell.exe", "-NoLogo", "-NoProfile", "-NonInteractive", "-ExecutionPolicy", "RemoteSigned",
                "-File", copy,
            ]
        }
        return ["cmd.exe", "/d", "/c", copy]
    }

    private static func suffix(of path: String) -> String {
        URL(filePath: path).pathExtension.lowercased()
    }
}

// A copy into each clone: to `guest`, or into the matrix's guest folder under its own name.
public struct MatrixCopy: Hashable, Sendable {
    // An absolute path on the Mac.
    public var local: String
    public var guest: String?

    public init(local: String, guest: String? = nil) {
        self.local = local
        self.guest = guest
    }
}

// What the person asks of a test matrix, before osmatesd says what each machine is.
public struct MatrixRequest: Hashable, Sendable {
    // Machines or templates, each cloned once, in this order.
    public var machines: [String]
    // The program, or for scripts its options, whose arguments each script gives.
    public var process: GuestProcessRequest
    public var scripts: [MatrixScript]
    public var copiesIn: [MatrixCopy]
    // Guest paths, each copied to the machine's `artifacts` folder under its last name; a relative one is in the
    // guest folder.
    public var copiesOut: [String]
    // An absolute path on the Mac, with a folder per machine.
    public var folder: String
    // At most this many at once; nil leaves it to the Mac's limits.
    public var parallel: Int?

    public init(
        machines: [String], process: GuestProcessRequest, scripts: [MatrixScript] = [], copiesIn: [MatrixCopy] = [],
        copiesOut: [String] = [], folder: String, parallel: Int? = nil
    ) {
        self.machines = machines
        self.process = process
        self.scripts = scripts
        self.copiesIn = copiesIn
        self.copiesOut = copiesOut
        self.folder = folder
        self.parallel = parallel
    }

    // Where scripts and the copies that name no guest path go: a folder every account reads, so a program on the
    // desktop runs them too. A script runs there unless the request names another working directory.
    public static func guestFolder(on system: GuestOperatingSystem) -> String {
        system == .windows ? #"C:\Users\Public\"# : "/tmp/"
    }

    // The machine's run: its script or the program, the copies in, and the copies out into its folder; nil when no
    // script runs on its system.
    public func run(of machine: String, system: GuestOperatingSystem) -> RunRequest? {
        var process = process
        let folder = Self.guestFolder(on: system)
        var copiesIn = copiesIn.map { FileCopy(host: $0.local, guest: $0.guest ?? folder) }
        if !scripts.isEmpty {
            guard let script = scripts.first(where: { $0.runs(on: system) }) else { return nil }
            process.arguments = script.arguments(on: system)
            process.workingDirectory = process.workingDirectory ?? String(folder.dropLast())
            copiesIn.insert(FileCopy(host: script.path, guest: folder), at: 0)
        }
        let artifacts = MatrixPaths.artifacts(of: machine, in: self.folder)
        return RunRequest(
            source: machine, process: process, copiesIn: copiesIn,
            copiesOut: copiesOut.map { path in
                let guest = path.hasPrefix("/") || GuestFile.isWindowsPath(path) ? path : folder + path
                return FileCopy(host: artifacts + "/" + GuestFile.lastComponent(of: path), guest: guest)
            },
            queue: true)
    }
}

// The matrix's folder: junit.xml, and for each machine its streams and the files it copied out.
public enum MatrixPaths {
    public static let report = "junit.xml"

    public static func machine(_ machine: String, in folder: String) -> String {
        folder + "/" + machine
    }

    public static func artifacts(of machine: String, in folder: String) -> String {
        Self.machine(machine, in: folder) + "/artifacts"
    }

    public static func output(_ stream: GuestOutputStream, of machine: String, in folder: String) -> String {
        Self.machine(machine, in: folder) + "/" + stream.rawValue + ".txt"
    }
}

// One machine of a matrix, as osmatesd's library has it.
public struct MatrixEntry: Hashable, Sendable {
    public var machine: String
    public var operatingSystem: GuestOperatingSystem
    // The configured size, which the clone has too.
    public var memorySize: UInt64
    public var run: RunRequest

    public init(machine: String, operatingSystem: GuestOperatingSystem, memorySize: UInt64, run: RunRequest) {
        self.machine = machine
        self.operatingSystem = operatingSystem
        self.memorySize = memorySize
        self.run = run
    }
}

// A matrix as it runs: each machine's entry and what may run at once.
public struct MatrixPlan: Hashable, Sendable {
    public var entries: [MatrixEntry]
    public var limits: MatrixLimits
    public var folder: String

    public init(entries: [MatrixEntry], limits: MatrixLimits, folder: String) {
        self.entries = entries
        self.limits = limits
        self.folder = folder
    }
}

// What a matrix came to, and the end of each machine's streams that its report carries.
public struct MatrixRun: Hashable, Sendable {
    public var result: MatrixResult
    public var kept: [String: [GuestOutputStream: KeptOutput]]

    public init(result: MatrixResult, kept: [String: [GuestOutputStream: KeptOutput]]) {
        self.result = result
        self.kept = kept
    }

    public var junit: JUnitReport { result.junit(kept: kept) }
}

// How many of a matrix's clones run at once: the person's cap, the framework's two macOS machines, and the memory
// that the machines which ran when the matrix began leave the Mac, keeping `HostCapacity.memoryKeptForTheMac`
// (ADR-0185).
public struct MatrixLimits: Hashable, Sendable {
    public var parallel: Int?
    public var macOS: Int
    // What the clones may take at once, by their configured sizes; nil for no bound.
    public var memory: UInt64?

    public init(parallel: Int? = nil, macOS: Int = MacOSSlots.count, memory: UInt64? = nil) {
        self.parallel = parallel
        self.macOS = macOS
        self.memory = memory
    }

    public init(parallel: Int?, host: UInt64, inUse: UInt64) {
        let usable = host - min(host, HostCapacity.memoryKeptForTheMac)
        self.init(parallel: parallel, memory: usable - min(usable, inUse))
    }

    // While none of the matrix's clones run, the next one starts whatever its size, as the first machine at login
    // does, so a matrix never waits for nothing.
    public func admits(_ entry: MatrixEntry, besides running: [MatrixEntry]) -> Bool {
        admits(
            entry.operatingSystem, entry.memorySize, running: running.count,
            macOSRunning: running.count(where: { $0.operatingSystem == .macOS }),
            taken: running.reduce(UInt64(0)) { $0 + $1.memorySize })
    }

    // A trajectory run's clones of one machine, counted by the same rule as `admits` (ADR-0203).
    public func concurrent(_ count: Int, system: GuestOperatingSystem, memorySize: UInt64) -> Int {
        var running = 1
        while running < count {
            let (taken, overflow) = memorySize.multipliedReportingOverflow(by: UInt64(running))
            guard !overflow,
                admits(system, memorySize, running: running, macOSRunning: system == .macOS ? running : 0, taken: taken)
            else { break }
            running += 1
        }
        return running
    }

    private func admits(
        _ system: GuestOperatingSystem, _ memorySize: UInt64, running: Int, macOSRunning: Int, taken: UInt64
    ) -> Bool {
        guard running > 0 else { return true }
        if let parallel, running >= parallel { return false }
        if system == .macOS, macOSRunning >= macOS { return false }
        if let memory {
            let (total, overflow) = taken.addingReportingOverflow(memorySize)
            if overflow || total > memory { return false }
        }
        return true
    }

    // The first entry in line that has room; one that waits for a macOS place or more memory holds back none behind
    // it.
    public func next(of waiting: [MatrixEntry], besides running: [MatrixEntry]) -> Int? {
        waiting.firstIndex { admits($0, besides: running) }
    }
}

public enum MatrixOutcome: String, Codable, Hashable, Sendable, CaseIterable {
    // Every step did its work and the program exited 0.
    case passed
    // The program exited otherwise, or the clone could not be deleted.
    case failed
    // The run stopped at a step that could not do its work.
    case error
    // Control-C or a stop ended it, or it never started.
    case cancelled
}

// A step's result, as the report's testcase gives it.
public enum MatrixStepOutcome: String, Codable, Hashable, Sendable, CaseIterable {
    case passed, failed, error, skipped
}

public struct MatrixStepResult: Codable, Hashable, Sendable {
    public var step: RunStep
    public var outcome: MatrixStepOutcome
    public var elapsed: Milliseconds
    public var problem: String?

    public init(
        step: RunStep, outcome: MatrixStepOutcome, elapsed: Milliseconds = .milliseconds(0), problem: String? = nil
    ) {
        self.step = step
        self.outcome = outcome
        self.elapsed = elapsed
        self.problem = problem
    }
}

public struct MatrixStreamOutput: Codable, Hashable, Sendable {
    public var stream: GuestOutputStream
    public var bytes: UInt64
    // Where the whole stream is on the Mac; nil when it could not be written.
    public var file: String?

    public init(stream: GuestOutputStream, bytes: UInt64, file: String?) {
        self.stream = stream
        self.bytes = bytes
        self.file = file
    }
}

public struct MatrixMachineResult: Codable, Hashable, Sendable {
    public var machine: String
    public var operatingSystem: GuestOperatingSystem
    public var outcome: MatrixOutcome
    // The run's job, nil when it never started.
    public var job: JobID?
    public var clone: String?
    public var started: Date?
    public var elapsed: Milliseconds
    public var exit: GuestProcessState?
    // Why the run stopped short of its end.
    public var failure: ServiceFailure?
    public var steps: [MatrixStepResult]
    public var output: [MatrixStreamOutput]
    public var copiedOut: [TransferResult]

    public init(
        machine: String, operatingSystem: GuestOperatingSystem, outcome: MatrixOutcome, job: JobID? = nil,
        clone: String? = nil, started: Date? = nil, elapsed: Milliseconds = .milliseconds(0),
        exit: GuestProcessState? = nil, failure: ServiceFailure? = nil, steps: [MatrixStepResult] = [],
        output: [MatrixStreamOutput] = [], copiedOut: [TransferResult] = []
    ) {
        self.machine = machine
        self.operatingSystem = operatingSystem
        self.outcome = outcome
        self.job = job
        self.clone = clone
        self.started = started
        self.elapsed = elapsed
        self.exit = exit
        self.failure = failure
        self.steps = steps
        self.output = output
        self.copiedOut = copiedOut
    }
}

// What `osmates matrix --json` prints (ADR-0185).
public struct MatrixResult: Codable, Hashable, Sendable {
    public var outcome: MatrixOutcome
    public var started: Date
    public var elapsed: Milliseconds
    public var folder: String
    // The JUnit XML report, in the folder.
    public var report: String
    public var machines: [MatrixMachineResult]

    public init(
        outcome: MatrixOutcome, started: Date, elapsed: Milliseconds, folder: String, machines: [MatrixMachineResult]
    ) {
        self.outcome = outcome
        self.started = started
        self.elapsed = elapsed
        self.folder = folder
        report = folder + "/" + MatrixPaths.report
        self.machines = machines
    }

    // Cancelled once any machine was, then failed or an error once any machine was, passed only when all passed.
    public static func outcome(of machines: [MatrixMachineResult]) -> MatrixOutcome {
        let outcomes = Set(machines.map(\.outcome))
        if outcomes.contains(.cancelled) { return .cancelled }
        if outcomes.contains(.error) { return .error }
        if outcomes.contains(.failed) { return .failed }
        return .passed
    }
}

// The end of a stream the report carries; the whole stream is in the machine's folder.
public struct KeptOutput: Hashable, Sendable {
    public static let limit = 1 << 20

    public private(set) var data = Data()
    // Bytes before `data` that the report leaves out.
    public private(set) var dropped: UInt64 = 0

    public init() {}

    public mutating func append(_ chunk: Data) {
        data.append(chunk)
        if data.count > Self.limit {
            let cut = data.count - Self.limit
            dropped += UInt64(cut)
            data.removeFirst(cut)
        }
    }

    // Invalid UTF-8, as a cut can leave at the start, becomes U+FFFD.
    public func text(file: String) -> String {
        let text = String(decoding: data, as: UTF8.self)
        guard dropped > 0 else { return text }
        return "[\(dropped) bytes before this are in \(file)]\n" + text
    }
}

// A run's steps from its job's, with what each came to: the step a failed run was in has its error, the steps it
// did not reach are skipped, and a clone that was not deleted fails its delete step.
public enum MatrixSteps {
    public static func results(
        of status: JobStatus, planned: [RunStep], exit: GuestProcessState?, endedAt: Date
    ) -> [MatrixStepResult] {
        let logged = status.steps ?? []
        let stopped: JobStep? =
            switch status.state {
            case .succeeded, .running: nil
            case .failed, .cancelled: logged.last { $0.step != .delete } ?? logged.last
            }
        var results: [MatrixStepResult] = []
        for step in RunStep.allCases {
            guard let entry = logged.last(where: { $0.step == step }) else {
                if planned.contains(step) {
                    results.append(MatrixStepResult(step: step, outcome: .skipped, problem: notReached(stopped)))
                }
                continue
            }
            let end = entry.ended ?? endedAt
            let elapsed = Milliseconds(Duration.seconds(max(0, end.timeIntervalSince(entry.started))))
            var result = MatrixStepResult(step: step, outcome: .passed, elapsed: elapsed, problem: entry.problem)
            if let problem = entry.problem {
                result.outcome = .failed
                result.problem = problem
            } else if entry == stopped {
                result.outcome = .error
                result.problem =
                    status.state == .cancelled
                    ? "The run was cancelled." : status.failure?.explanation.description ?? "The run failed."
            } else if step == .program, let exit, let problem = exitProblem(exit) {
                result.outcome = .failed
                result.problem = problem
            }
            results.append(result)
        }
        return results
    }

    // The steps of a run that never got a job.
    public static func notStarted(planned: [RunStep], failure: ServiceFailure?) -> [MatrixStepResult] {
        planned.enumerated().map { index, step in
            if index == 0, let failure {
                return MatrixStepResult(step: step, outcome: .error, problem: failure.explanation.description)
            }
            return MatrixStepResult(
                step: step, outcome: .skipped,
                problem: failure == nil ? "The matrix ended before this machine started." : "The run did not start.")
        }
    }

    // Nil for a program that exited 0.
    public static func exitProblem(_ exit: GuestProcessState) -> String? {
        if exit.timedOut { return "The program ran out of time." }
        if let signal = exit.signal { return "The program was ended by signal \(signal)." }
        guard let code = exit.exitCode else { return "The program's exit status is unknown." }
        return code == 0 ? nil : "The program exited \(code)."
    }

    private static func notReached(_ stopped: JobStep?) -> String {
        stopped.map { "Not run: the run stopped at \($0.step.title)." } ?? "Not run."
    }
}

extension MatrixResult {
    // A testsuite per machine and a testcase per step, its program's streams on the program's testcase (ADR-0185).
    public func junit(kept: [String: [GuestOutputStream: KeptOutput]]) -> JUnitReport {
        JUnitReport(
            name: "test matrix",
            suites: machines.map { machine in
                var properties = [
                    JUnitProperty("machine", machine.machine),
                    JUnitProperty("system", machine.operatingSystem.rawValue),
                ]
                if let clone = machine.clone {
                    properties.append(JUnitProperty("clone", clone))
                }
                if let job = machine.job {
                    properties.append(JUnitProperty("job", job.description))
                }
                if let code = machine.exit?.exitCode {
                    properties.append(JUnitProperty("exitCode", String(code)))
                }
                let streams = kept[machine.machine] ?? [:]
                return JUnitSuite(
                    name: machine.machine, timestamp: machine.started, time: machine.elapsed.seconds,
                    properties: properties,
                    cases: machine.steps.map { step in
                        let isProgram = step.step == .program && step.outcome != .skipped
                        return JUnitCase(
                            name: step.step.title, classname: machine.machine, time: step.elapsed.seconds,
                            result: Self.result(of: step),
                            systemOut: isProgram
                                ? streams[.standardOutput]?.text(file: Self.file(.standardOutput, of: machine)) : nil,
                            systemErr: isProgram
                                ? streams[.standardError]?.text(file: Self.file(.standardError, of: machine)) : nil)
                    })
            }, time: elapsed.seconds)
    }

    private static func file(_ stream: GuestOutputStream, of machine: MatrixMachineResult) -> String {
        machine.machine + "/" + stream.rawValue + ".txt"
    }

    private static func result(of step: MatrixStepResult) -> JUnitCase.Result {
        let message = step.problem ?? ""
        switch step.outcome {
        case .passed: return .passed
        case .failed: return .failure(message: firstLine(message), type: step.step.rawValue, detail: message)
        case .error: return .error(message: firstLine(message), type: step.step.rawValue, detail: message)
        case .skipped: return .skipped(message: message)
        }
    }

    private static func firstLine(_ text: String) -> String {
        text.split(separator: "\n", maxSplits: 1).first.map(String.init) ?? text
    }
}

extension Milliseconds {
    public var seconds: Double { Double(count) / 1000 }
}
