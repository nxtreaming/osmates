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
        // The guest restarts after update/apply: the old agent answers after the boot, naming no failure.
        case restarts
        // Another build comes back.
        case becomes(GuestAgentIdentity)
        // Nothing answers again.
        case vanishes
        // The connection drops while the payload goes, before update/apply; the guest then runs `then`, such as the
        // build its seed installed meanwhile, or the same agent.
        case dropsTransfer(then: GuestAgentIdentity? = nil)
    }

    // What power/off does (ADR-0049).
    public enum PowerOffOutcome: Sendable {
        // The guest powers off: `whenPoweredOff` runs.
        case powersOff
        // The agent answers with this error, as when Windows refuses.
        case refused(String)
        // The agent answers -32007, as Linux's and macOS's do.
        case unavailable
        // No answer until the request is given up.
        case hangs
        // The agent says yes, and the guest keeps running.
        case ignored
        // The guest powers off before the answer goes out: the connection closes, and the machine's stop event comes a
        // moment later, as on the engine.
        case powersOffUnanswered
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
        var holdsClockSettings = false
        var refusedClockSettings = 0
        var diskFlushes = 0
        var holdsDiskFlushes = false
        var powerOffOutcome = PowerOffOutcome.powersOff
        var powerOffs = 0
        var whenPoweredOff: (@Sendable (Duration) -> Void)?
        var clipboard = FakeClipboard()
        var displays: [DisplaySpec] = []
        var shownDisplay: (width: Int, height: Int)?
        var hasDisplaySet = true
        var displaySetHangs = false
        var displayKeepsItsSize = false
        var desktopRefusals = 0
        var displayScale = 1
        var sessionScale = 1
        var session = GuestSessionState(isGraphical: true, user: "dat")
        var holdsSessionState = false
        var endless: Set<String> = []
        var nextProcess = 0
        var sharesRoot: String?
        var addresses = FakeGuestAgent.info.addresses
        var drops: [(paths: [String], point: DisplayPoint)] = []
        var dropEffect = DropEffect.copy
        var dragged: [GuestDraggedFile] = []
        var takes: [DisplayPoint] = []
        var holdsDrops = false
        var heldDrops = 0
        var accessibility = FakeAccessibility()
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
            case .restarts:
                state.identity?.failedUpdate = nil
                state.connected = false
                throw ServiceError.guestAgentUnavailable("The guest closed the connection.")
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

    // The texts the host has put on the clipboard.
    public var clipboard: [String] {
        state.withLock { $0.clipboard.sets.compactMap(\.content.text) }
    }

    public var clipboardSets: [FakeClipboard.Set] {
        state.withLock { $0.clipboard.sets }
    }

    public var clipboardReads: [ClipboardPart] {
        state.withLock { $0.clipboard.reads }
    }

    public var clipboardWatches: Int {
        state.withLock { $0.clipboard.watches }
    }

    public var clipboardSequence: UInt64 {
        state.withLock { $0.clipboard.sequence }
    }

    // What the guest's clipboard answers to every request instead, such as -32007's error.
    public var clipboardRefusal: ServiceError? {
        get { state.withLock { $0.clipboard.refusal } }
        set { state.withLock { $0.clipboard.refusal = newValue } }
    }

    // What it answers to watches and reads only, as a macOS agent, which sets text.
    public var clipboardReadRefusal: ServiceError? {
        get { state.withLock { $0.clipboard.readRefusal } }
        set { state.withLock { $0.clipboard.readRefusal = newValue } }
    }

    // `fileBytes` and `textBytes` stand for what the helper measures, as for content over the limits.
    public func copyInGuest(
        _ content: ClipboardContent, concealed: Bool = false, fileBytes: UInt64 = 0, fileCount: Int? = nil,
        textBytes: UInt64? = nil
    ) {
        state.withLock { state in
            state.clipboard.sequence += 1
            state.clipboard.content = content
            state.clipboard.origin = .guest
            state.clipboard.concealed = concealed
            state.clipboard.fileBytes = fileBytes
            state.clipboard.fileCount = fileCount
            state.clipboard.textBytes = textBytes
        }
    }

    // Another program renders what it copied, which starts a new sequence with the same content.
    public func renderInGuest() {
        state.withLock { $0.clipboard.sequence += 1 }
    }

    // Other content at a sequence the host has seen, which the host must not take as the same.
    public func replaceClipboard(with content: ClipboardContent, origin: ClipboardOrigin, at sequence: UInt64) {
        state.withLock { state in
            state.clipboard.sequence = sequence
            state.clipboard.content = content
            state.clipboard.origin = origin
        }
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
        var info = Self.info
        (info.sharesRoot, info.addresses) = state.withLock { ($0.sharesRoot, $0.addresses) }
        return info
    }

    // What the guest reports of its interfaces' addresses.
    public var addresses: [GuestAddress] {
        get { state.withLock { $0.addresses } }
        set { state.withLock { $0.addresses = newValue } }
    }

    // Where Windows mounted the shares, once it has (ADR-0043).
    public var sharesRoot: String? {
        get { state.withLock { $0.sharesRoot } }
        set { state.withLock { $0.sharesRoot = newValue } }
    }

    // What the window at a drop's point does with the files.
    public var dropEffect: DropEffect {
        get { state.withLock { $0.dropEffect } }
        set { state.withLock { $0.dropEffect = newValue } }
    }

    public var drops: [(paths: [String], point: DisplayPoint)] {
        state.withLock { $0.drops }
    }

    // While set, a drop waits, as in a guest whose vCPUs are held; `heldDrops` counts those that came meanwhile.
    public var holdsDrops: Bool {
        get { state.withLock { $0.holdsDrops } }
        set { state.withLock { $0.holdsDrops = newValue } }
    }

    public var heldDrops: Int {
        state.withLock { $0.heldDrops }
    }

    public func dropFiles(_ paths: [String], at point: DisplayPoint) async throws -> DropEffect {
        try checkConnected()
        if holdsDrops {
            state.withLock { $0.heldDrops += 1 }
            while holdsDrops {
                try await Task.sleep(for: .milliseconds(10))
            }
        }
        return try state.withLock { state in
            _ = try Self.clipboardUser(of: state.session)
            state.drops.append((paths, point))
            return state.dropEffect
        }
    }

    // The files of the user's drag in the guest, which the next take hands over once.
    public var dragged: [GuestDraggedFile] {
        get { state.withLock { $0.dragged } }
        set { state.withLock { $0.dragged = newValue } }
    }

    public var takes: [DisplayPoint] {
        state.withLock { $0.takes }
    }

    public func takeDraggedFiles(at point: DisplayPoint) async throws -> [GuestDraggedFile] {
        try checkConnected()
        return try state.withLock { state in
            _ = try Self.clipboardUser(of: state.session)
            state.takes.append(point)
            defer { state.dragged = [] }
            return state.dragged
        }
    }

    // While set, session/state waits, as in an agent that does not answer.
    public var holdsSessionState: Bool {
        get { state.withLock { $0.holdsSessionState } }
        set { state.withLock { $0.holdsSessionState = newValue } }
    }

    public func sessionState() async throws -> GuestSessionState {
        try checkConnected()
        while holdsSessionState {
            try await Task.sleep(for: .milliseconds(10))
        }
        return session
    }

    public func watchClipboard(after sequence: UInt64?, waiting wait: Duration) async throws -> GuestClipboardState {
        try checkConnected()
        state.withLock { $0.clipboard.watches += 1 }
        let deadline = ContinuousClock.now + wait
        while true {
            let state = try clipboardState()
            if state.sequence != sequence || ContinuousClock.now >= deadline { return state }
            try await Task.sleep(for: min(deadline - ContinuousClock.now, Self.pollInterval))
        }
    }

    public func readClipboard(_ part: ClipboardPart, of clipboardState: GuestClipboardState) async throws
        -> ClipboardContent
    {
        try checkConnected()
        return try state.withLock { state in
            if let refusal = state.clipboard.refusal ?? state.clipboard.readRefusal { throw refusal }
            _ = try Self.clipboardUser(of: state.session)
            guard clipboardState.sequence == state.clipboard.sequence else { throw ServiceError.clipboardChanged }
            state.clipboard.reads.append(part)
            let content = state.clipboard.content
            switch part {
            case .text: return ClipboardContent(text: content.text)
            case .image: return ClipboardContent(image: content.image)
            case .files: return ClipboardContent(files: content.files)
            }
        }
    }

    public func setClipboard(_ content: ClipboardContent, origin: ClipboardOrigin, concealed: Bool) async throws
        -> UInt64
    {
        try checkConnected()
        return try state.withLock { state in
            if let refusal = state.clipboard.refusal { throw refusal }
            _ = try Self.clipboardUser(of: state.session)
            state.clipboard.sequence += 1
            state.clipboard.content = content
            state.clipboard.origin = origin
            state.clipboard.concealed = concealed
            state.clipboard.fileBytes = 0
            state.clipboard.fileCount = nil
            state.clipboard.textBytes = nil
            state.clipboard.sets.append(
                FakeClipboard.Set(
                    content: content, origin: origin, concealed: concealed, sequence: state.clipboard.sequence))
            return state.clipboard.sequence
        }
    }

    public static let clipboardFolder = "C:\\Users\\dat\\AppData\\Local\\Temp\\OSMates Clipboard"

    // Windows keeps the clipboard from the agent while nobody is signed in or the screen is locked.
    private static func clipboardUser(of session: GuestSessionState) throws -> String {
        guard let user = session.user else { throw ServiceError.guestNotSignedIn(atScreen: nil) }
        if session.isLocked == true { throw ServiceError.guestScreenLocked(user: user) }
        return user
    }

    private func clipboardState() throws -> GuestClipboardState {
        try state.withLock { state in
            if let refusal = state.clipboard.refusal ?? state.clipboard.readRefusal { throw refusal }
            let user = try Self.clipboardUser(of: state.session)
            let clipboard = state.clipboard
            let content = clipboard.content
            let digest = { (data: Data) in SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() }
            return GuestClipboardState(
                sequence: clipboard.sequence, origin: clipboard.origin, isConcealed: clipboard.concealed, user: user,
                folder: Self.clipboardFolder,
                text: content.text.map {
                    let bytes = clipboard.textBytes ?? UInt64($0.utf8.count)
                    return .init(
                        bytes: bytes,
                        digest: bytes <= UInt64(ClipboardLimits.maximumText) ? digest(Data($0.utf8)) : nil)
                },
                image: content.image.map {
                    .init(
                        width: $0.width, height: $0.height,
                        digest: ClipboardLimits.imageFits(width: $0.width, height: $0.height) ? digest($0.png) : nil)
                },
                files: content.files.map { files in
                    let count = clipboard.fileCount ?? files.count
                    return .init(
                        count: count, bytes: clipboard.fileBytes,
                        digest: ClipboardLimits.filesFit(count: count, bytes: clipboard.fileBytes)
                            ? digest(Data(files.joined(separator: "\n").utf8)) : nil)
                })
        }
    }

    // While set, a flush waits, as in a guest whose vCPUs are held.
    public var holdsDiskFlushes: Bool {
        get { state.withLock { $0.holdsDiskFlushes } }
        set { state.withLock { $0.holdsDiskFlushes = newValue } }
    }

    public func flushDisks() async throws {
        try checkConnected()
        while holdsDiskFlushes {
            try await Task.sleep(for: .milliseconds(10))
        }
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

    // While set, a clock setting waits, as in a guest whose vCPUs are held.
    public var holdsClockSettings: Bool {
        get { state.withLock { $0.holdsClockSettings } }
        set { state.withLock { $0.holdsClockSettings = newValue } }
    }

    // The next `count` clock settings fail, as when the agent does not answer in time.
    public func refuseClockSettings(_ count: Int) {
        state.withLock { $0.refusedClockSettings = count }
    }

    public func setClock(to date: Date) async throws {
        try checkConnected()
        while holdsClockSettings {
            try await Task.sleep(for: .milliseconds(10))
        }
        try state.withLock { state in
            if state.refusedClockSettings > 0 {
                state.refusedClockSettings -= 1
                throw ServiceError.guestAgentUnavailable("The agent did not answer.")
            }
            state.clockSettings.append(
                ClockSetting(date: date, build: state.identity?.build, commandsBefore: state.commands.count))
        }
    }

    public var powerOffOutcome: PowerOffOutcome {
        get { state.withLock { $0.powerOffOutcome } }
        set { state.withLock { $0.powerOffOutcome = newValue } }
    }

    public var powerOffs: Int {
        state.withLock { $0.powerOffs }
    }

    // What the guest's power-off does to its machine, whose stop event comes after the given time.
    public var whenPoweredOff: (@Sendable (Duration) -> Void)? {
        get { state.withLock { $0.whenPoweredOff } }
        set { state.withLock { $0.whenPoweredOff = newValue } }
    }

    public func powerOff() async throws {
        try checkConnected()
        let (outcome, poweredOff) = state.withLock { state in
            state.powerOffs += 1
            return (state.powerOffOutcome, state.whenPoweredOff)
        }
        switch outcome {
        case .powersOff:
            poweredOff?(.zero)
        case .refused(let reason):
            throw ServiceError.guestRequestFailed(reason)
        case .unavailable:
            throw ServiceError.guestFeatureUnavailable("the agent shuts down Windows guests only")
        case .hangs:
            try await Task.sleep(for: .seconds(3600))
        case .ignored:
            break
        case .powersOffUnanswered:
            poweredOff?(.milliseconds(100))
            disconnect()
            throw ServiceError.guestAgentUnavailable("The connection is closed.")
        }
    }

    // MARK: - Accessibility (ADR-0058)

    // The tree the agent answers, with the display size of each answer in turn, the last for every later one.
    public var accessibilityTree: AccessibilityTree {
        get { state.withLock { $0.accessibility.tree } }
        set { state.withLock { $0.accessibility.tree = newValue } }
    }

    public var accessibilityDisplays: [(width: Int, height: Int)] {
        get { state.withLock { $0.accessibility.displays } }
        set { state.withLock { $0.accessibility.displays = newValue } }
    }

    // What an action answers, by its kind; one not set is an invoke with nothing to compare.
    public var actionResults: [ElementActionKind: ElementActionResult] {
        get { state.withLock { $0.accessibility.results } }
        set { state.withLock { $0.accessibility.results = newValue } }
    }

    // Both methods answer this, as -32007 in Linux or -32008 while a prompt shows.
    public var accessibilityRefusal: ServiceError? {
        get { state.withLock { $0.accessibility.refusal } }
        set { state.withLock { $0.accessibility.refusal = newValue } }
    }

    // While set, an act waits, as for a provider that takes its time.
    public var holdsActs: Bool {
        get { state.withLock { $0.accessibility.holdsActs } }
        set {
            let released: [CheckedContinuation<Void, Never>] = state.withLock { state in
                state.accessibility.holdsActs = newValue
                guard !newValue else { return [] }
                defer { state.accessibility.held = [] }
                return state.accessibility.held
            }
            for continuation in released {
                continuation.resume()
            }
        }
    }

    public var heldActs: Int {
        state.withLock { $0.accessibility.heldCount }
    }

    public var treeRequests: [(request: AccessibilityTreeRequest, epoch: UInt64)] {
        state.withLock { $0.accessibility.trees }
    }

    public var acts: [(action: ElementAction, epoch: UInt64)] {
        state.withLock { $0.accessibility.acts }
    }

    public func accessibilityTree(_ request: AccessibilityTreeRequest, epoch: UInt64) async throws
        -> AccessibilityTree
    {
        try checkConnected()
        return try state.withLock { state in
            if let refusal = state.accessibility.refusal { throw refusal }
            state.accessibility.trees.append((request, epoch))
            state.accessibility.epoch = epoch
            var tree = state.accessibility.tree
            if let display = state.accessibility.displays.first {
                (tree.displayWidth, tree.displayHeight) = display
                if state.accessibility.displays.count > 1 {
                    state.accessibility.displays.removeFirst()
                }
            }
            tree.scope = request.scope == .focused && tree.scope == .screen ? .screen : request.scope
            return tree
        }
    }

    public static let staleReason =
        "it is from another session helper or from before the machine's agent connected again"

    // A ref read under another epoch is stale, as a new connection makes the guest's refs.
    public func act(_ action: ElementAction, epoch: UInt64) async throws -> ElementActionResult {
        try checkConnected()
        try state.withLock { state in
            if let refusal = state.accessibility.refusal { throw refusal }
            state.accessibility.acts.append((action, epoch))
            guard state.accessibility.epoch == epoch else {
                throw ServiceError.staleElement(ref: action.ref, reason: Self.staleReason)
            }
        }
        await withCheckedContinuation { continuation in
            let free = state.withLock { state -> CheckedContinuation<Void, Never>? in
                guard state.accessibility.holdsActs else { return continuation }
                state.accessibility.held.append(continuation)
                state.accessibility.heldCount += 1
                return nil
            }
            free?.resume()
        }
        return state.withLock { state in
            state.accessibility.results[action.kind]
                ?? ElementActionResult(
                    pattern: .invoke, effect: .unknown,
                    element: state.accessibility.tree.elements.first { $0.ref == action.ref })
        }
    }

    private func checkConnected() throws {
        guard isConnected else { throw ServiceError.guestAgentUnavailable("The connection is closed.") }
    }
}

// The accessibility tree of a FakeGuestAgent.
struct FakeAccessibility: Sendable {
    var tree = AccessibilityTree(displayWidth: 1920, displayHeight: 1200, scope: .focused, elements: [], walked: 0)
    var displays: [(width: Int, height: Int)] = []
    var results: [ElementActionKind: ElementActionResult] = [:]
    var refusal: ServiceError?
    var holdsActs = false
    var held: [CheckedContinuation<Void, Never>] = []
    var heldCount = 0
    var epoch: UInt64?
    var trees: [(AccessibilityTreeRequest, UInt64)] = []
    var acts: [(ElementAction, UInt64)] = []
}

// The guest's clipboard of a FakeGuestAgent.
public struct FakeClipboard: Sendable {
    public struct Set: Equatable, Sendable {
        public var content: ClipboardContent
        public var origin: ClipboardOrigin
        public var concealed: Bool
        public var sequence: UInt64
    }

    var sequence: UInt64 = 1
    var content = ClipboardContent()
    var origin = ClipboardOrigin.guest
    var concealed = false
    var fileBytes: UInt64 = 0
    var fileCount: Int?
    var textBytes: UInt64?
    var sets: [Set] = []
    var reads: [ClipboardPart] = []
    var watches = 0
    var refusal: ServiceError?
    var readRefusal: ServiceError?
}
