import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization

// Lines in memory: what the helper writes `lines` yields, and what the other side sends `sent` keeps (ADR-0151).
public final class FakeLineChannel: LineChannel, Sendable {
    public let lines: AsyncStream<Data>
    private let continuation: AsyncStream<Data>.Continuation
    private let state = Mutex((sent: [Data](), finished: false, closed: false, refusing: false))

    public init() {
        (lines, continuation) = AsyncStream.makeStream(bufferingPolicy: .unbounded)
    }

    public var sent: [Data] { state.withLock { $0.sent } }
    public var finished: Bool { state.withLock { $0.finished } }
    public var closed: Bool { state.withLock { $0.closed } }

    // The helper's side.
    public func deliver(_ line: Data) {
        continuation.yield(line)
    }

    public func end() {
        continuation.finish()
    }

    // Sends fail from now on, as after the helper's end went.
    public func refuse() {
        state.withLock { $0.refusing = true }
    }

    public func send(_ line: Data) async -> Bool {
        state.withLock { state in
            guard !state.refusing, !state.closed else { return false }
            state.sent.append(line)
            return true
        }
    }

    public func finishWriting() {
        state.withLock { $0.finished = true }
    }

    public func close() {
        state.withLock { $0.closed = true }
        continuation.finish()
    }
}

// osmatesd's side of This Network for the helper's tests: pairings it answers, Macs it keeps, dials it takes back.
public final class FakeRemoteDeviceHelper: RemoteDeviceHelperService, RemoteDeviceRequests, Sendable {
    public struct Dialed: Sendable {
        public var dial: RemoteDialID
        public var outcome: RemoteDialOutcome
        public var socket: FileHandle?
    }

    private struct State {
        var reports: [RemoteNetworkState] = []
        var asks: [PairingAsk] = []
        var askEnded: [DeviceFingerprint] = []
        var forgotten: [DeviceFingerprint] = []
        var remembered: [RemoteMac] = []
        var dialed: [Dialed] = []
        var connections: [(RemoteDeviceID, DeviceProtocol.Route, Bool)] = []
        var answers: [(ApprovalID, ApprovalAnswer, RemoteDeviceID)] = []
        var questions: [[ApprovalRequest]] = []
        var cursors: [UInt64?] = []
        var paired: [PairedMac] = []
        var machines: [RemoteMachine] = []
        var pairingAnswer: PairingAnswer = .refused(.closed)
        var answering: CheckedContinuation<PairingAnswer, Never>?
        var keysDone: [(DeviceKeyRequest, DeviceKeyOutcome)] = []
        var signIns: [(String, Bool, RemoteDeviceID)] = []
        var controls: [(PersonControl, String, RemoteDeviceID)] = []
        var undoTargets: [String: RemoteSessionUndo] = [:]
        var undos: [(String, UUID, RemoteDeviceID)] = []
        var powers: [(RemoteMachinePower, String, RemoteDeviceID)] = []
        // Sign Ins that wait for `releaseSignIns()`, nil while each answers at once.
        var heldSignIns: [CheckedContinuation<Void, Never>]?
    }

    private let state = Mutex(State())

    public init(paired: [PairedMac] = [], machines: [RemoteMachine] = []) {
        state.withLock {
            $0.paired = paired
            $0.machines = machines
        }
    }

    public var reports: [RemoteNetworkState] { state.withLock { $0.reports } }
    public var asks: [PairingAsk] { state.withLock { $0.asks } }
    public var askEnded: [DeviceFingerprint] { state.withLock { $0.askEnded } }
    public var forgotten: [DeviceFingerprint] { state.withLock { $0.forgotten } }
    public var remembered: [RemoteMac] { state.withLock { $0.remembered } }
    public var dialed: [Dialed] { state.withLock { $0.dialed } }
    public var connections: [(RemoteDeviceID, DeviceProtocol.Route, Bool)] { state.withLock { $0.connections } }
    public var answers: [(ApprovalID, ApprovalAnswer, RemoteDeviceID)] { state.withLock { $0.answers } }
    // Each Sign In a device asked for: the machine, whether it assumed a lock, and the device.
    public var signIns: [(String, Bool, RemoteDeviceID)] { state.withLock { $0.signIns } }
    public var controls: [(PersonControl, String, RemoteDeviceID)] { state.withLock { $0.controls } }
    public var undos: [(String, UUID, RemoteDeviceID)] { state.withLock { $0.undos } }
    public var powers: [(RemoteMachinePower, String, RemoteDeviceID)] { state.withLock { $0.powers } }

    // An undo that expects another snapshot is refused as osmatesd refuses it.
    public func setSessionUndo(_ undo: RemoteSessionUndo?, of machine: String) {
        state.withLock { $0.undoTargets[machine] = undo }
    }
    // The sequence each read of the questions came after.
    public var cursors: [UInt64?] { state.withLock { $0.cursors } }

    // The person typed the code, or the window ended: the ask that waits gets this.
    public func answerPairing(_ answer: PairingAnswer) {
        let waiting = state.withLock { state in
            defer { state.answering = nil }
            state.pairingAnswer = answer
            return state.answering
        }
        waiting?.resume(returning: answer)
    }

    public func ask(_ questions: [ApprovalRequest]) {
        state.withLock { $0.questions.append(questions) }
    }

    public func reportNetwork(_ report: RemoteNetworkState) async throws {
        state.withLock { $0.reports.append(report) }
    }

    public var keysDone: [(DeviceKeyRequest, DeviceKeyOutcome)] { state.withLock { $0.keysDone } }

    public func deviceKeyDone(_ request: DeviceKeyRequest, _ outcome: DeviceKeyOutcome) async throws {
        state.withLock { $0.keysDone.append((request, outcome)) }
    }

    public func askPairing(_ ask: PairingAsk) async throws -> PairingAnswer {
        await withCheckedContinuation { continuation in
            state.withLock { state in
                state.asks.append(ask)
                state.answering = continuation
            }
        }
    }

    public func pairingAskEnded(_ fingerprint: DeviceFingerprint) async throws {
        let waiting = state.withLock { state in
            state.askEnded.append(fingerprint)
            defer { state.answering = nil }
            return state.answering
        }
        waiting?.resume(returning: .refused(.closed))
    }

    public func forgetPairedMac(_ fingerprint: DeviceFingerprint) async throws {
        state.withLock { $0.forgotten.append(fingerprint) }
    }

    public func rememberRemoteMac(_ mac: RemoteMac) async throws -> RemoteMac {
        state.withLock { $0.remembered.append(mac) }
        return mac
    }

    // A copy of the descriptor, as XPC hands osmatesd one, since the helper closes its own once this returns.
    public func dialed(_ dial: RemoteDialID, _ outcome: RemoteDialOutcome, socket: FileHandle?) async throws {
        let copy = socket.map { FileHandle(fileDescriptor: dup($0.fileDescriptor), closeOnDealloc: true) }
        state.withLock { $0.dialed.append(Dialed(dial: dial, outcome: outcome, socket: copy)) }
    }

    public func deviceConnection(
        _ device: RemoteDeviceID, route: DeviceProtocol.Route, address: String, opened: Bool
    ) async throws -> DeviceReference {
        let mac = state.withLock { state in
            state.connections.append((device, route, opened))
            return state.paired.first { $0.id == device }
        }
        guard let mac else { throw ServiceError.deviceNotAllowed("it isn't paired with this Mac") }
        return mac.reference
    }

    public func machines(as device: RemoteDeviceID) async throws -> [RemoteMachine] {
        state.withLock { $0.machines }
    }

    public func questions(as device: RemoteDeviceID, after sequence: UInt64?, waiting wait: Duration) async throws
        -> [ApprovalRequest]
    {
        state.withLock { $0.cursors.append(sequence) }
        let deadline = ContinuousClock.now + wait
        repeat {
            if let batch = state.withLock({ $0.questions.isEmpty ? nil : $0.questions.removeFirst() }) {
                return batch
            }
            try await Task.sleep(for: .milliseconds(5))
        } while ContinuousClock.now < deadline
        return []
    }

    public func answer(_ question: ApprovalID, with answer: ApprovalAnswer, as device: RemoteDeviceID) async throws {
        state.withLock { $0.answers.append((question, answer, device)) }
    }

    public func signIn(_ machine: String, assumingLocked: Bool, as device: RemoteDeviceID) async throws
        -> Verification
    {
        await withCheckedContinuation { continuation in
            let waits = state.withLock { state -> Bool in
                state.signIns.append((machine, assumingLocked, device))
                guard state.heldSignIns != nil else { return false }
                state.heldSignIns?.append(continuation)
                return true
            }
            if !waits { continuation.resume() }
        }
        return Verification(.verified, "the login screen went away")
    }

    // From now on a Sign In answers only at `releaseSignIns()`, as one that waits for the login screen.
    public func holdSignIns() {
        state.withLock { $0.heldSignIns = $0.heldSignIns ?? [] }
    }

    public func releaseSignIns() {
        let waiting = state.withLock { state in
            defer { state.heldSignIns = nil }
            return state.heldSignIns ?? []
        }
        for continuation in waiting {
            continuation.resume()
        }
    }

    public func control(_ change: PersonControl, of machine: String, as device: RemoteDeviceID) async throws {
        state.withLock { $0.controls.append((change, machine, device)) }
    }

    public func sessionUndo(of machine: String, as device: RemoteDeviceID) async throws -> RemoteSessionUndo? {
        state.withLock { $0.undoTargets[machine] }
    }

    public func undoAgentSession(of machine: String, expecting snapshot: UUID, as device: RemoteDeviceID)
        async throws
    {
        let latest = state.withLock { state in
            state.undos.append((machine, snapshot, device))
            return state.undoTargets[machine]
        }
        guard let latest else {
            throw ServiceError.invalidInput("\(machine) has no snapshot of an agent's session to go back to.")
        }
        guard latest.snapshot == snapshot else {
            throw ServiceError.sessionSnapshotChanged(machine: machine, latest: "newer")
        }
    }

    public func power(_ action: RemoteMachinePower, of machine: String, as device: RemoteDeviceID) async throws {
        state.withLock { $0.powers.append((action, machine, device)) }
    }
}

// The person's paired Macs and pairing window for the app's models, in memory.
public actor FakeRemoteDeviceService: RemoteDeviceService {
    public private(set) var devices = RemoteDevices(thisMac: nil, paired: [], reached: [])
    public private(set) var status = PairingStatus(open: false)
    public private(set) var typed: [String] = []
    public private(set) var unpaired: [String] = []
    public private(set) var keyAsks: [DeviceKeyRequest.Action] = []
    // What the next ask of the device key comes to; a new key drops every pairing.
    public var keyOutcome: DeviceKeyOutcome = .ready(DeviceFingerprint(spki: Data("this Mac".utf8)))
    public private(set) var closes = 0
    private var code = "123456"
    // Opens, typed codes and closes that wait for `release()`, nil while each answers at once.
    private var held: [CheckedContinuation<Void, Never>]?
    // Status asks that wait for `answerStatus(_:)`, cancelled or not, nil while each answers by itself.
    private var heldStatuses: [CheckedContinuation<PairingStatus, any Error>]?

    public init(devices: RemoteDevices = RemoteDevices(thisMac: nil, paired: [], reached: [])) {
        self.devices = devices
    }

    // From now on an open, a typed code or a close answers only at `release()`, as an osmatesd that answers late.
    public func hold() {
        held = held ?? []
    }

    public var waiting: Int {
        held?.count ?? 0
    }

    public func release() {
        let waiting = held ?? []
        held = nil
        for continuation in waiting {
            continuation.resume()
        }
    }

    private func answerWhenReleased() async {
        guard held != nil else { return }
        await withCheckedContinuation { held?.append($0) }
    }

    // From now on a status ask waits for the test's answer, as a long poll osmatesd answers late.
    public func holdStatuses() {
        heldStatuses = heldStatuses ?? []
    }

    public var waitingStatuses: Int {
        heldStatuses?.count ?? 0
    }

    // The oldest waiting ask gets `answer`.
    public func answerStatus(_ answer: Result<PairingStatus, ServiceError>) {
        guard let first = heldStatuses?.first else { return }
        heldStatuses?.removeFirst()
        first.resume(with: answer)
    }

    // Every waiting ask gets the window as it is, and asks answer by themselves again.
    public func releaseStatuses() {
        let waiting = heldStatuses ?? []
        heldStatuses = nil
        for continuation in waiting {
            continuation.resume(returning: status)
        }
    }

    // A Mac connected inside the window and shows `code`.
    public func asked(by name: String, fingerprint: DeviceFingerprint, code: String) {
        self.code = code
        status.askingName = name
        status.askingFingerprint = fingerprint
        status.sequence += 1
    }

    public func remoteDevices() async throws -> RemoteDevices { devices }

    public func unpairDevice(_ name: String) async throws -> DeviceReference {
        unpaired.append(name)
        if let mac = devices.paired.first(where: { $0.id.rawValue == name || $0.name == name }) {
            devices.paired.removeAll { $0.id == mac.id }
            return mac.reference
        }
        guard let mac = devices.reached.first(where: { $0.id.rawValue == name || $0.name == name }) else {
            throw ServiceError.invalidInput(RemoteDeviceProblem.noSuchMac(name).description)
        }
        devices.reached.removeAll { $0.id == mac.id }
        return DeviceReference(id: mac.id, name: mac.name, fingerprint: mac.fingerprint)
    }

    public func openPairingWindow() async throws -> PairingStatus {
        await answerWhenReleased()
        status = PairingStatus(
            open: true, expires: .now.addingTimeInterval(PairingWindow.length), sequence: status.sequence + 1)
        return status
    }

    public func pairingStatus(after sequence: UInt64?, waiting wait: Duration) async throws -> PairingStatus {
        if heldStatuses != nil {
            return try await withCheckedThrowingContinuation { heldStatuses?.append($0) }
        }
        let deadline = ContinuousClock.now + wait
        while sequence == status.sequence, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        return status
    }

    public func typePairingCode(_ typed: String) async throws -> PairingTyped {
        await answerWhenReleased()
        self.typed.append(typed)
        guard let name = status.askingName, let fingerprint = status.askingFingerprint else {
            return .ended(.nobodyAsked)
        }
        guard PairingCode.typed(typed) == code else {
            status.triesLeft -= 1
            status.sequence += 1
            return .wrong(triesLeft: status.triesLeft)
        }
        let mac = PairedMac(name: name, fingerprint: fingerprint, pairedAt: .now)
        devices.paired.append(mac)
        status.open = false
        status.paired = mac
        status.ended = .paired
        status.sequence += 1
        return .paired(mac)
    }

    public func closePairingWindow() async throws {
        await answerWhenReleased()
        closes += 1
        status.open = false
        status.ended = status.ended ?? .closed
        status.sequence += 1
    }

    public func setKeyOutcome(_ outcome: DeviceKeyOutcome) {
        keyOutcome = outcome
    }

    public func allowDeviceKey() async throws -> RemoteStatus {
        keyAsks.append(.allow)
        return keyStatus()
    }

    public func renewDeviceKey() async throws -> DeviceKeyRenewal {
        keyAsks.append(.renew)
        guard case .ready(let fingerprint) = keyOutcome else { throw ServiceError.remoteUnavailable("no new key") }
        let dropped =
            devices.paired.map(\.reference)
            + devices.reached.map { DeviceReference(id: $0.id, name: $0.name, fingerprint: $0.fingerprint) }
        devices = RemoteDevices(thisMac: fingerprint, paired: [], reached: [])
        return DeviceKeyRenewal(status: keyStatus(), dropped: dropped)
    }

    private func keyStatus() -> RemoteStatus {
        let problem: DeviceKeyProblem? = if case .refused(let problem) = keyOutcome { problem } else { nil }
        return RemoteStatus(
            settings: RemoteSettings(network: true), tokens: 0, connections: 0, helperRunning: true,
            networkListening: problem == nil, networkProblem: problem?.reason, fingerprint: devices.thisMac,
            deviceKey: problem, pairedMacs: devices.paired.count, reachedMacs: devices.reached.count)
    }
}
