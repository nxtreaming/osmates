import CryptoKit
import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Runs a process by handing its command and input to `respond` once the input closes, as a program that reads all of
// its input before it writes does. A program named in `endless` runs until it is signalled. Its identity says which
// build it is, and an update replaces it as `updateOutcomes` say (ADR-0040).
public final class FakeGuestAgent: GuestAgent, GuestAgentUpdater {
    public typealias Responder = @Sendable (GuestCommand) -> GuestCommandResult

    // What an update leads to, one per update the host applies.
    public enum UpdateOutcome: Sendable {
        // The guest then runs the package's build.
        case replaced
        // update/apply answers with this error, and the agent stays.
        case refused(String)
        // update/write answers with this error, and the agent stays.
        case refusesTransfer(String)
        // update/write answers that another connection is writing an update, and the agent stays.
        case busy
        // The old agent comes back, saying why or not.
        case keepsItsBuild(reason: String?)
        // Another build comes back.
        case becomes(GuestAgentIdentity)
        // Nothing answers again.
        case vanishes
        // The connection drops while the payload goes, before update/apply; the guest then runs `then`, such as the
        // build its seed installed meanwhile, or the same agent.
        case dropsTransfer(then: GuestAgentIdentity? = nil)
    }

    private struct Process {
        var request: GuestProcessRequest
        var input = Data()
        var inputClosed: Bool
        var outputs: [GuestOutputStream: Data] = [:]
        var exit: GuestProcessState?
        var signals: [GuestSignal] = []
    }

    public struct ClockSetting: Sendable {
        public var date: Date
        public var build: GuestAgentBuild?
        // How many commands the agent had run before.
        public var commandsBefore: Int
    }

    private struct State {
        var identity: GuestAgentIdentity?
        var speaksProtocol = true
        var reachable = true
        var updateOutcomes: [UpdateOutcome] = []
        var sentPackages: [GuestAgentPackage] = []
        var appliedPackages: [GuestAgentPackage] = []
        var holdsUpdates = false
        var heldUpdates: [CheckedContinuation<Void, Never>] = []
        var connected = true
        var commands: [GuestCommand] = []
        var processes: [String: Process] = [:]
        var released: [String] = []
        var files: [String: Data] = [:]
        var owners: [String: String] = [:]
        var clockSettings: [ClockSetting] = []
        var diskFlushes = 0
        var clipboard: [String] = []
        var displays: [DisplaySpec] = []
        var shownDisplay: (width: Int, height: Int)?
        var hasDisplaySet = true
        var displaySetHangs = false
        var displayKeepsItsSize = false
        var desktopRefusals = 0
        var displayScale = 1
        var sessionScale = 1
        var session = GuestSessionState(isGraphical: true, user: "dat")
        var endless: Set<String> = []
        var nextProcess = 0
    }

    private let state: Mutex<State>
    private let respond: Responder

    public init(
        identity: GuestAgentIdentity? = FakeGuestAgent.identity(),
        respond: @escaping Responder = { _ in GuestCommandResult(exitCode: 0) }
    ) {
        state = Mutex(State(identity: identity))
        self.respond = respond
    }

    // MARK: - Identity and updates

    public static func build(_ byte: UInt8) -> GuestAgentBuild {
        do {
            return try GuestAgentBuild(String(repeating: String(format: "%02x", byte), count: 32))
        } catch {
            preconditionFailure(String(describing: error))
        }
    }

    // The build of the agents the app carries in tests.
    public static let appBuild = build(0xAA)

    public static func identity(
        _ build: GuestAgentBuild = appBuild, system: GuestOperatingSystem = .linux,
        failedUpdate: GuestAgentFailedUpdate? = nil
    ) -> GuestAgentIdentity {
        GuestAgentIdentity(
            version: "0.2.0", build: build, system: system, architecture: "aarch64", failedUpdate: failedUpdate)
    }

    public static func package(for system: GuestOperatingSystem, build: GuestAgentBuild = appBuild)
        -> GuestAgentPackage
    {
        let payload = Data("osmates-agent \(system.rawValue) \(build.short)".utf8)
        return GuestAgentPackage(
            system: system, architecture: "aarch64", version: "0.2.0", agentBuild: build, payload: payload,
            payloadSHA256: SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined())
    }

    public static let packages: [GuestAgentPackage] = [.linux, .macOS, .windows].map { package(for: $0) }

    // Nil for an agent from before ADR-0040.
    public var identity: GuestAgentIdentity? {
        get { state.withLock { $0.identity } }
        set { state.withLock { $0.identity = newValue } }
    }

    // False for an agent of another protocol, which serves only updates.
    public var speaksProtocol: Bool {
        get { state.withLock { $0.speaksProtocol } }
        set { state.withLock { $0.speaksProtocol = newValue } }
    }

    public var isReachable: Bool {
        get { state.withLock { $0.reachable } }
        set { state.withLock { $0.reachable = newValue } }
    }

    public var updateOutcomes: [UpdateOutcome] {
        get { state.withLock { $0.updateOutcomes } }
        set { state.withLock { $0.updateOutcomes = newValue } }
    }

    public var sentPackages: [GuestAgentPackage] {
        state.withLock { $0.sentPackages }
    }

    public var appliedPackages: [GuestAgentPackage] {
        state.withLock { $0.appliedPackages }
    }

    public func holdUpdates() {
        state.withLock { $0.holdsUpdates = true }
    }

    public func releaseUpdates() {
        let held = state.withLock { state in
            state.holdsUpdates = false
            defer { state.heldUpdates = [] }
            return state.heldUpdates
        }
        for update in held {
            update.resume()
        }
    }

    public func send(_ package: GuestAgentPackage) async throws {
        try checkConnected()
        await withCheckedContinuation { continuation in
            let holds = state.withLock { state in
                if state.holdsUpdates {
                    state.heldUpdates.append(continuation)
                }
                return state.holdsUpdates
            }
            if !holds {
                continuation.resume()
            }
        }
        try state.withLock { state in
            state.sentPackages.append(package)
            switch state.updateOutcomes.first {
            case .refusesTransfer(let reason):
                state.updateOutcomes.removeFirst()
                throw ServiceError.guestRequestFailed(reason)
            case .busy:
                state.updateOutcomes.removeFirst()
                throw ServiceError.guestAgentBusy("another connection is writing an update")
            case .dropsTransfer(let then):
                state.updateOutcomes.removeFirst()
                if let then {
                    state.identity = then
                    state.speaksProtocol = true
                }
                state.connected = false
                throw ServiceError.guestAgentUnavailable("The guest closed the connection.")
            default:
                break
            }
        }
    }

    // The agent ends the connection after it answers.
    public func apply(_ package: GuestAgentPackage) async throws {
        try checkConnected()
        try state.withLock { state in
            let outcome = state.updateOutcomes.isEmpty ? .replaced : state.updateOutcomes.removeFirst()
            state.appliedPackages.append(package)
            switch outcome {
            case .refused(let reason):
                throw ServiceError.guestRequestFailed(reason)
            case .replaced, .dropsTransfer, .refusesTransfer, .busy:
                state.identity = Self.identity(package.agentBuild, system: package.system)
                state.speaksProtocol = true
            case .keepsItsBuild(let reason):
                state.identity?.failedUpdate = reason.map {
                    GuestAgentFailedUpdate(build: package.agentBuild, reason: $0)
                }
            case .becomes(let other):
                state.identity = other
                state.speaksProtocol = true
            case .vanishes:
                state.reachable = false
            }
            state.connected = false
        }
    }

    public func close() {
        disconnect()
    }

    public var isConnected: Bool {
        state.withLock { $0.connected }
    }

    public func disconnect() {
        state.withLock { $0.connected = false }
    }

    public func reconnect() {
        state.withLock { $0.connected = true }
    }

    public var endless: Set<String> {
        get { state.withLock { $0.endless } }
        set { state.withLock { $0.endless = newValue } }
    }

    public var commands: [GuestCommand] {
        state.withLock { $0.commands }
    }

    public var releasedProcesses: [String] {
        state.withLock { $0.released }
    }

    public func signals(of process: String) -> [GuestSignal] {
        state.withLock { $0.processes[process]?.signals ?? [] }
    }

    public var diskFlushes: Int {
        state.withLock { $0.diskFlushes }
    }

    public var clockSettings: [ClockSetting] {
        state.withLock { $0.clockSettings }
    }

    public var clipboard: [String] {
        state.withLock { $0.clipboard }
    }

    public var session: GuestSessionState {
        get { state.withLock { $0.session } }
        set { state.withLock { $0.session = newValue } }
    }

    // The displays display/set was asked for, in order.
    public var displays: [DisplaySpec] {
        state.withLock { $0.displays }
    }

    // The mode Windows shows, which a machine's display shows too; nil before display/set.
    public var shownDisplay: (width: Int, height: Int)? {
        get { state.withLock { $0.shownDisplay } }
        set { state.withLock { $0.shownDisplay = newValue } }
    }

    // False for a system without display/set, as Linux and macOS are.
    public var hasDisplaySet: Bool {
        get { state.withLock { $0.hasDisplaySet } }
        set { state.withLock { $0.hasDisplaySet = newValue } }
    }

    // display/set does not answer until it is cancelled.
    public var displaySetHangs: Bool {
        get { state.withLock { $0.displaySetHangs } }
        set { state.withLock { $0.displaySetHangs = newValue } }
    }

    // Windows answers display/set, but the display keeps the size it shows.
    public var displayKeepsItsSize: Bool {
        get { state.withLock { $0.displayKeepsItsSize } }
        set { state.withLock { $0.displayKeepsItsSize = newValue } }
    }

    // display/set answers that a secure desktop shows this many times more, as Windows' welcome screen makes it do for
    // a moment after a sign-in.
    public var desktopRefusals: Int {
        get { state.withLock { $0.desktopRefusals } }
        set { state.withLock { $0.desktopRefusals = newValue } }
    }

    // The scale the user's session draws at, which it took when the user signed in.
    public var sessionScale: Int {
        get { state.withLock { $0.sessionScale } }
        set { state.withLock { $0.sessionScale = newValue } }
    }

    // A user takes the scale display/set last set when they sign in.
    public func signIn(_ user: String) {
        state.withLock { state in
            state.session = GuestSessionState(isGraphical: true, user: user)
            state.sessionScale = state.displayScale
        }
    }

    public func owner(of path: String) -> String? {
        state.withLock { $0.owners[path] }
    }

    public subscript(file path: String) -> Data? {
        get { state.withLock { $0.files[path] } }
        set { state.withLock { $0.files[path] = newValue } }
    }

    // A program on the desktop needs the account it names, or anyone, signed in at the screen.
    public func startProcess(_ request: GuestProcessRequest) async throws -> String {
        try checkConnected()
        if request.runsOnDesktop {
            let session = session
            guard let user = session.user, !session.showsLoginScreen else {
                throw ServiceError.guestNotSignedIn(atScreen: nil)
            }
            if let expected = request.user, expected != user {
                throw ServiceError.guestNotSignedIn(atScreen: user)
            }
        }
        let id = state.withLock { state in
            state.nextProcess += 1
            let id = String(format: "%016x", state.nextProcess)
            state.processes[id] = Process(request: request, inputClosed: !request.takesInput)
            return id
        }
        finishIfReady(id)
        return id
    }

    public func writeInput(_ data: Data, closing: Bool, to process: String, waiting wait: Duration) async throws
        -> Int
    {
        try checkConnected()
        try state.withLock { state in
            guard var record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
            guard !record.inputClosed else { throw ServiceError.guestInputClosed }
            record.input.append(data)
            record.inputClosed = closing
            state.processes[process] = record
        }
        finishIfReady(process)
        return data.count
    }

    public func readOutput(
        _ stream: GuestOutputStream, of process: String, at offset: UInt64, length: Int, waiting wait: Duration
    ) async throws -> GuestOutputChunk {
        try checkConnected()
        func chunk() throws -> GuestOutputChunk {
            try state.withLock { state in
                guard let record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
                let output = record.outputs[stream] ?? Data()
                let start = min(Int(offset), output.count)
                let end = min(start + length, output.count)
                return GuestOutputChunk(
                    data: output.subdata(in: start..<end), offset: offset,
                    isEnd: record.exit != nil && end == output.count)
            }
        }
        let first = try chunk()
        guard first.data.isEmpty, !first.isEnd, wait > .zero else { return first }
        try await Task.sleep(for: min(wait, Self.pollInterval))
        return try chunk()
    }

    public func waitForProcess(_ process: String, upTo wait: Duration) async throws -> GuestProcessState {
        try checkConnected()
        func current() throws -> GuestProcessState {
            try state.withLock { state in
                guard let record = state.processes[process] else { throw ServiceError.noSuchGuestProcess(process) }
                return record.exit ?? GuestProcessState(isRunning: true)
            }
        }
        let first = try current()
        guard first.isRunning, wait > .zero else { return first }
        try await Task.sleep(for: min(wait, Self.pollInterval))
        return try current()
    }

    // How long a wait for a running process lasts here, however long the caller would wait.
    static let pollInterval = Duration.milliseconds(2)

    public func signalProcess(_ process: String, with signal: GuestSignal) async throws {
        try checkConnected()
        try state.withLock { state in
            guard state.processes[process] != nil else { throw ServiceError.noSuchGuestProcess(process) }
            state.processes[process]?.signals.append(signal)
            if state.processes[process]?.exit == nil {
                state.processes[process]?.exit = GuestProcessState(isRunning: false, signal: 9)
            }
        }
    }

    public func releaseProcess(_ process: String) async throws {
        try checkConnected()
        state.withLock { state in
            state.processes[process] = nil
            state.released.append(process)
        }
    }

    // The process's command runs once its input is complete.
    private func finishIfReady(_ process: String) {
        guard
            let command = state.withLock({ state -> GuestCommand? in
                guard let record = state.processes[process], record.inputClosed, record.exit == nil else { return nil }
                let request = record.request
                guard !state.endless.contains(request.arguments[0]) else { return nil }
                return GuestCommand(
                    request.arguments, environment: request.environment, workingDirectory: request.workingDirectory,
                    user: request.user, standardInput: request.takesInput ? record.input : nil,
                    timeout: request.timeout ?? GuestCommand.defaultTimeout, runsOnDesktop: request.runsOnDesktop,
                    architecture: request.architecture)
            })
        else { return }
        let result = respond(command)
        state.withLock { state in
            state.commands.append(command)
            state.processes[process]?.outputs = [
                .standardOutput: result.standardOutput, .standardError: result.standardError,
            ]
            state.processes[process]?.exit = GuestProcessState(
                isRunning: false, exitCode: result.exitCode, signal: result.signal, timedOut: result.timedOut)
        }
    }

    public func read(_ path: String, offset: UInt64, length: Int) async throws -> GuestFileChunk {
        try checkConnected()
        guard let contents = self[file: path] else { throw ServiceError.guestRequestFailed("cannot open \(path)") }
        let start = min(Int(offset), contents.count)
        let end = min(start + length, contents.count)
        return GuestFileChunk(data: contents.subdata(in: start..<end), isEnd: end - start < length)
    }

    public func write(_ chunk: GuestFileWrite) async throws {
        try checkConnected()
        try state.withLock { state in
            var contents: Data
            if chunk.truncates {
                contents = Data()
            } else {
                guard let existing = state.files[chunk.path] else {
                    throw ServiceError.guestRequestFailed("cannot open \(chunk.path)")
                }
                contents = existing
            }
            let end = Int(chunk.offset) + chunk.data.count
            if contents.count < end {
                contents.append(Data(count: end - contents.count))
            }
            contents.replaceSubrange(Int(chunk.offset)..<end, with: chunk.data)
            state.files[chunk.path] = contents
            if chunk.truncates {
                state.owners[chunk.path] = chunk.owner
            }
        }
    }

    public func status(ofFile path: String) async throws -> GuestFileStatus {
        try checkConnected()
        if let contents = self[file: path] {
            return GuestFileStatus(kind: .file, size: UInt64(contents.count))
        }
        let folder = path.hasSuffix("/") ? path : path + "/"
        guard state.withLock({ $0.files.keys.contains { $0.hasPrefix(folder) } }) else {
            throw ServiceError.guestRequestFailed("cannot stat \(path): No such file or directory")
        }
        return GuestFileStatus(kind: .directory, size: 0)
    }

    public func digest(ofFile path: String) async throws -> GuestFileDigest {
        try checkConnected()
        guard let contents = self[file: path] else { throw ServiceError.guestRequestFailed("cannot open \(path)") }
        let hash = SHA256.hash(data: contents).map { String(format: "%02x", $0) }.joined()
        return GuestFileDigest(size: UInt64(contents.count), sha256: hash)
    }

    public static let info = GuestInfo(
        hostname: "fake", operatingSystem: "Fake Linux", kernel: "6.12",
        addresses: [GuestAddress(interface: "enp0s1", address: "192.168.64.2")])

    public func info() async throws -> GuestInfo {
        try checkConnected()
        return Self.info
    }

    public func sessionState() async throws -> GuestSessionState {
        try checkConnected()
        return session
    }

    public func setClipboard(_ text: String) async throws {
        try checkConnected()
        try state.withLock { state in
            guard state.session.user != nil else { throw ServiceError.guestNotSignedIn(atScreen: nil) }
            state.clipboard.append(text)
        }
    }

    public func flushDisks() async throws {
        try checkConnected()
        state.withLock { $0.diskFlushes += 1 }
    }

    // What the agent answers when Windows refuses the mode with ERROR_ACCESS_DENIED.
    public static let secureDesktop = "no user's desktop is on the screen: a secure desktop shows"

    // Needs a user's desktop at the screen: nobody signed in, the login screen or the elevation prompt refuse it.
    public func setDisplay(_ display: DisplaySpec) async throws -> GuestDisplayState {
        try checkConnected()
        if displaySetHangs {
            try await Task.sleep(for: .seconds(3600))
        }
        return try state.withLock { state in
            guard state.hasDisplaySet else { throw ServiceError.guestFeatureUnavailable("no display/set in Linux") }
            guard state.session.user != nil, !state.session.showsLoginScreen else {
                throw ServiceError.guestNotSignedIn(atScreen: nil, reason: "no one is signed in at the screen")
            }
            guard !state.session.dialogs.contains(.elevation) else {
                throw ServiceError.guestNotSignedIn(atScreen: nil, reason: Self.secureDesktop)
            }
            guard state.desktopRefusals == 0 else {
                state.desktopRefusals -= 1
                throw ServiceError.guestNotSignedIn(atScreen: nil, reason: Self.secureDesktop)
            }
            state.displays.append(display)
            if !state.displayKeepsItsSize {
                state.shownDisplay = (display.width, display.height)
            }
            state.displayScale = display.scale
            return GuestDisplayState(
                width: display.width, height: display.height, dpi: 96 * state.sessionScale, scale: display.scale)
        }
    }

    public func setClock(to date: Date) async throws {
        try checkConnected()
        state.withLock { state in
            state.clockSettings.append(
                ClockSetting(date: date, build: state.identity?.build, commandsBefore: state.commands.count))
        }
    }

    private func checkConnected() throws {
        guard isConnected else { throw ServiceError.guestAgentUnavailable("The connection is closed.") }
    }
}
