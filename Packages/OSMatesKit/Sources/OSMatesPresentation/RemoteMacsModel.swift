import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation
import Synchronization

// Read only; a paired Mac's questions come as this Mac's sheet (ADR-0151 point 7).
@MainActor
@Observable
public final class RemoteMacsModel {
    public struct Mac: Identifiable, Hashable, Sendable {
        public var id: RemoteDeviceID
        public var name: String
        public var reachable: Bool
        public var machines: [RemoteMachine]
        public var problem: String?
    }

    public struct Timing: Sendable {
        public var devices: Duration
        public var retry: Duration
        public var longestRetry: Duration

        public init(
            devices: Duration = .seconds(10), retry: Duration = .seconds(2), longestRetry: Duration = .seconds(60)
        ) {
            self.devices = devices
            self.retry = retry
            self.longestRetry = longestRetry
        }
    }

    // A question is announced with its Mac's id, which its notification links back to, and the Mac's name.
    public struct Alerts {
        public var announce: @MainActor (RemoteDeviceID, String, ApprovalRequest) -> Void
        public var withdraw: @MainActor (ApprovalID) -> Void

        public init(
            announce: @escaping @MainActor (RemoteDeviceID, String, ApprovalRequest) -> Void = { _, _, _ in },
            withdraw: @escaping @MainActor (ApprovalID) -> Void = { _ in }
        ) {
            self.announce = announce
            self.withdraw = withdraw
        }
    }

    // A Mac's events connection, and its sheet's reads of what that brought.
    private struct Following {
        var events: Task<Void, Never>
        var questions: Task<Void, Never>
        // What a remote machine window asks of the Mac on the same connection.
        var requests: RemoteMachineRequests
    }

    public private(set) var macs: [Mac] = []
    // Each Mac's questions, which the sheet answers through that Mac's helper.
    public private(set) var approvals: [RemoteDeviceID: ApprovalModel] = [:]
    // The Mac whose question a link or a notification asked for, which comes first while that Mac asks.
    private var requested: RemoteDeviceID?
    @ObservationIgnored private let devices: any RemoteDeviceService
    @ObservationIgnored private let connect: RemoteMacLines
    @ObservationIgnored private let alerts: Alerts
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private var followers: [RemoteDeviceID: Following] = [:]
    @ObservationIgnored private var following: Task<Void, Never>?

    public init(
        devices: any RemoteDeviceService, connect: @escaping RemoteMacLines, alerts: Alerts = Alerts(),
        timing: Timing = Timing()
    ) {
        self.devices = devices
        self.connect = connect
        self.alerts = alerts
        self.timing = timing
    }

    // The requested Mac's question, else the first open question of any paired Mac, with that Mac.
    public var current: (mac: Mac, question: ApprovalRequest)? {
        let order = macs.filter { $0.id == requested } + macs.filter { $0.id != requested }
        for mac in order {
            if let question = approvals[mac.id]?.current { return (mac, question) }
        }
        return nil
    }

    // A question no longer open, and any other link, changes nothing.
    @discardableResult
    public func open(_ url: URL) -> Bool {
        guard let link = RemoteApprovalLink(url: url), let model = approvals[link.mac], model.show(link.question)
        else { return false }
        requested = link.mac
        return true
    }

    // The notification's Don't Allow, sent through that Mac's helper as the sheet's.
    public func deny(_ link: RemoteApprovalLink) async throws {
        guard let model = approvals[link.mac] else {
            throw ServiceError.remoteUnavailable("that Mac is no longer paired")
        }
        try await model.answer(link.question, with: .deny)
    }

    // Sign In from the password the other Mac keeps, typed there; it takes up to 3 minutes (ADR-0034, ADR-0174).
    public func signIn(_ machine: VirtualMachineID, on mac: RemoteDeviceID, assumingLocked: Bool) async throws
        -> Verification.Status
    {
        let event = try await ask(
            .signIn(machine: machine.description, assumingLocked: assumingLocked), of: mac, within: .seconds(180))
        guard case .signedIn(_, let status, let failure) = event else { throw RemoteMachineRequests.noAnswer }
        if let status { return status }
        throw ServiceError.remoteUnavailable(failure ?? "the other Mac didn't sign the machine in")
    }

    // The other Mac records it by this one (ADR-0085).
    public func control(_ change: PersonControl, of machine: VirtualMachineID, on mac: RemoteDeviceID) async throws {
        let event = try await ask(.control(machine: machine.description, change: change), of: mac, within: .seconds(15))
        guard case .controlled(_, _, let failure) = event else { throw RemoteMachineRequests.noAnswer }
        if let failure { throw ServiceError.remoteUnavailable(failure) }
    }

    public func sessionUndo(of machine: VirtualMachineID, on mac: RemoteDeviceID) async throws -> RemoteSessionUndo? {
        let event = try await ask(.sessionUndo(machine: machine.description), of: mac, within: .seconds(15))
        guard case .sessionUndo(_, let undo, let failure) = event else { throw RemoteMachineRequests.noAnswer }
        if let failure { throw ServiceError.remoteUnavailable(failure) }
        return undo
    }

    // A refusal for a newer session snapshot asks the person again, as the machine's window does (ADR-0077 point 10).
    public func undoAgentSession(
        of machine: VirtualMachineID, on mac: RemoteDeviceID, from undo: RemoteSessionUndo,
        confirming confirm: (RemoteSessionUndo) async -> Bool
    ) async throws {
        var undo = undo
        while await confirm(undo) {
            let event = try await ask(
                .undoAgentSession(machine: machine.description, expecting: undo.snapshot), of: mac,
                within: .seconds(600))
            guard case .undone(_, _, let failure) = event else { throw RemoteMachineRequests.noAnswer }
            guard let failure else { return }
            guard failure.code == ServiceError.EncodedCase.sessionSnapshotChanged.rawValue,
                let next = try await sessionUndo(of: machine, on: mac), next.snapshot != undo.snapshot
            else { throw ServiceError.remoteUnavailable(failure.message) }
            undo = next
        }
    }

    // A shutdown waits for the guest, Windows' updates included (ADR-0060).
    public func power(_ action: RemoteMachinePower, of machine: VirtualMachineID, on mac: RemoteDeviceID)
        async throws
    {
        let event = try await ask(.power(machine: machine.description, action: action), of: mac, within: .seconds(300))
        guard case .powered(_, _, let failure) = event else { throw RemoteMachineRequests.noAnswer }
        if let failure { throw ServiceError.remoteUnavailable(failure) }
    }

    private func ask(_ request: DeviceEventRequest, of mac: RemoteDeviceID, within wait: Duration) async throws
        -> DeviceEvent
    {
        guard let requests = followers[mac]?.requests else {
            throw ServiceError.remoteUnavailable("that Mac is no longer paired")
        }
        return try await requests.ask(request, within: wait)
    }

    // Once for the app's life, as the person's own questions are followed (ADR-0111).
    @discardableResult
    public func follow() -> Task<Void, Never> {
        if let following { return following }
        let task = Task { [weak self] in
            while !Task.isCancelled {
                await self?.reload()
                try? await Task.sleep(for: self?.timing.devices ?? .seconds(10))
            }
        }
        following = task
        return task
    }

    public func reload() async {
        guard let listing = try? await devices.remoteDevices() else { return }
        let reached = listing.reached
        for gone in followers.keys where !reached.contains(where: { $0.id == gone }) {
            if let following = followers.removeValue(forKey: gone) {
                following.events.cancel()
                following.questions.cancel()
                following.requests.detach()
            }
            for question in approvals.removeValue(forKey: gone)?.questions ?? [] {
                alerts.withdraw(question.id)
            }
            if requested == gone {
                requested = nil
            }
        }
        macs = reached.map { mac in
            macs.first { $0.id == mac.id }.map {
                var known = $0
                known.name = mac.name
                return known
            }
                ?? Mac(id: mac.id, name: mac.name, reachable: false, machines: [], problem: nil)
        }
        for mac in reached where followers[mac.id] == nil {
            let questions = RemoteQuestions()
            let id = mac.id
            let name = mac.name
            let model = ApprovalModel(
                access: questions,
                alerts: ApprovalModel.Alerts(
                    announce: { [alerts] question in alerts.announce(id, name, question) },
                    withdraw: { [alerts] id in alerts.withdraw(id) }))
            approvals[mac.id] = model
            let requests = RemoteMachineRequests()
            followers[mac.id] = Following(
                events: Task { [weak self] in await self?.follow(id, questions: questions, requests: requests) },
                questions: model.follow(), requests: requests)
        }
    }

    // One events connection at a time, again after a wait that grows while the Mac can't be reached.
    private func follow(_ id: RemoteDeviceID, questions: RemoteQuestions, requests: RemoteMachineRequests) async {
        var wait = timing.retry
        while !Task.isCancelled {
            do {
                let channel = try await connect(RemoteMacRequest(mac: id.rawValue, route: .events))
                questions.attach(channel)
                requests.attach(channel)
                update(id) { $0.problem = nil }
                for await line in channel.lines {
                    guard let event = try? DeviceFrames.event(line) else { break }
                    wait = timing.retry
                    take(event, from: id, questions: questions, requests: requests)
                }
                channel.close()
                questions.detach()
                requests.detach()
                update(id) { $0.reachable = false }
            } catch is CancellationError {
                return
            } catch {
                update(id) {
                    $0.reachable = false
                    $0.problem = Explanation(error).description
                }
            }
            try? await Task.sleep(for: wait)
            wait = min(wait * 2, timing.longestRetry)
        }
    }

    private func take(
        _ event: DeviceEvent, from id: RemoteDeviceID, questions: RemoteQuestions, requests: RemoteMachineRequests
    ) {
        switch event {
        case .opened:
            update(id) { $0.reachable = true }
        case .machines(let machines):
            update(id) {
                $0.reachable = true
                $0.machines = machines
            }
        case .questions(let asked):
            questions.deliver(asked)
        case .answered(let question, let failure):
            questions.acknowledge(question, failure: failure)
        case .caughtUp:
            questions.caughtUp()
        case .refused(let refusal):
            update(id) { $0.problem = refusal.message }
        // What a remote machine window asked for.
        case .signedIn, .controlled, .sessionUndo, .undone, .powered:
            requests.deliver(event)
        }
    }

    private func update(_ id: RemoteDeviceID, _ body: (inout Mac) -> Void) {
        guard let index = macs.firstIndex(where: { $0.id == id }) else { return }
        body(&macs[index])
    }
}

// Each waits for the host's answer of the same machine and kind, until the connection or the wait ends.
final class RemoteMachineRequests: Sendable {
    private enum Kind: Hashable {
        case signIn(String)
        case control(String, PersonControl)
        case sessionUndo(String)
        case undo(String, UUID)
        case power(String, RemoteMachinePower)

        init?(_ request: DeviceEventRequest) {
            switch request {
            case .signIn(let machine, _): self = .signIn(machine)
            case .control(let machine, let change): self = .control(machine, change)
            case .sessionUndo(let machine): self = .sessionUndo(machine)
            case .undoAgentSession(let machine, let snapshot): self = .undo(machine, snapshot)
            case .power(let machine, let action): self = .power(machine, action)
            case .answer: return nil
            }
        }

        init?(_ event: DeviceEvent) {
            switch event {
            case .signedIn(let machine, _, _): self = .signIn(machine)
            case .controlled(let machine, let change, _): self = .control(machine, change)
            case .sessionUndo(let machine, _, _): self = .sessionUndo(machine)
            case .undone(let machine, let snapshot, _): self = .undo(machine, snapshot)
            case .powered(let machine, let action, _): self = .power(machine, action)
            default: return nil
            }
        }
    }

    private struct Waiter {
        var id: UUID
        var kind: Kind
        var continuation: CheckedContinuation<DeviceEvent?, Never>
    }

    static let noAnswer = ServiceError.remoteUnavailable("the other Mac didn't answer")

    private let state = Mutex((channel: (any LineChannel)?.none, waiting: [Waiter]()))

    func attach(_ channel: any LineChannel) {
        state.withLock { $0.channel = channel }
    }

    // The connection went: nothing it carried will be answered.
    func detach() {
        let waiting = state.withLock { state in
            state.channel = nil
            defer { state.waiting = [] }
            return state.waiting
        }
        for waiter in waiting {
            waiter.continuation.resume(returning: nil)
        }
    }

    func deliver(_ event: DeviceEvent) {
        guard let kind = Kind(event) else { return }
        let answered = state.withLock { state in
            let answered = state.waiting.filter { $0.kind == kind }
            state.waiting.removeAll { $0.kind == kind }
            return answered
        }
        for waiter in answered {
            waiter.continuation.resume(returning: event)
        }
    }

    func ask(_ request: DeviceEventRequest, within wait: Duration) async throws -> DeviceEvent {
        guard let kind = Kind(request), let channel = state.withLock({ $0.channel }) else {
            throw ServiceError.remoteUnavailable("the other Mac can't be reached now")
        }
        let id = UUID()
        let timeout = Mutex<Task<Void, Never>?>(nil)
        defer { timeout.withLock { $0?.cancel() } }
        let answer = await withCheckedContinuation { continuation in
            state.withLock { $0.waiting.append(Waiter(id: id, kind: kind, continuation: continuation)) }
            timeout.withLock {
                $0 = Task { [weak self] in
                    try? await Task.sleep(for: wait)
                    guard !Task.isCancelled else { return }
                    self?.giveUp(id)
                }
            }
            Task {
                if await !channel.send(DeviceFrames.encode(request)) {
                    self.giveUp(id)
                }
            }
        }
        guard let answer else { throw Self.noAnswer }
        return answer
    }

    private func giveUp(_ id: UUID) {
        let waiter = state.withLock { state -> Waiter? in
            guard let index = state.waiting.firstIndex(where: { $0.id == id }) else { return nil }
            return state.waiting.remove(at: index)
        }
        waiter?.continuation.resume(returning: nil)
    }
}

// Answers go back through the Mac's helper and count once acknowledged there.
final class RemoteQuestions: AgentAccessService, Sendable {
    private struct State {
        var batches: [[ApprovalRequest]] = []
        var channel: (any LineChannel)?
        var acknowledged: [ApprovalID: String?] = [:]
        // Delivered open and not since delivered answered or expired.
        var open: [ApprovalID: ApprovalRequest] = [:]
        // What the connection brought before the host caught up; nil after.
        var seen: Set<ApprovalID>?
    }

    private let state = Mutex(State())

    func attach(_ channel: any LineChannel) {
        state.withLock { state in
            state.channel = channel
            state.seen = []
        }
    }

    func detach() {
        state.withLock { $0.channel = nil }
    }

    func deliver(_ questions: [ApprovalRequest]) {
        state.withLock { state in
            for question in questions {
                state.open[question.id] = question.state.isFinal ? nil : question
                state.seen?.insert(question.id)
            }
            state.batches.append(questions)
        }
    }

    // An open question from an earlier connection the host no longer has ends here, as an expired one does.
    func caughtUp() {
        state.withLock { state in
            guard let seen = state.seen else { return }
            state.seen = nil
            let gone = state.open.values.filter { !seen.contains($0.id) }.sorted { $0.sequence < $1.sequence }
            guard !gone.isEmpty else { return }
            for question in gone {
                state.open[question.id] = nil
            }
            state.batches.append(
                gone.map { question in
                    var ended = question
                    ended.state = .expired
                    return ended
                })
        }
    }

    func acknowledge(_ question: ApprovalID, failure: String?) {
        state.withLock { $0.acknowledged[question] = .some(failure) }
    }

    func approvals(after sequence: UInt64?, waiting wait: Duration) async throws -> [ApprovalRequest] {
        let deadline = ContinuousClock.now + wait
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let batch = state.withLock { state in state.batches.isEmpty ? nil : state.batches.removeFirst() }
            if let batch { return batch }
            try await Task.sleep(for: .milliseconds(100))
        }
        return []
    }

    // Answered once the other Mac says so; it records the answer by this Mac.
    func answer(_ id: ApprovalID, with answer: ApprovalAnswer) async throws {
        let channel = state.withLock { state in
            state.acknowledged[id] = nil
            return state.channel
        }
        guard let channel,
            await channel.send(DeviceFrames.encode(DeviceEventRequest.answer(id, answer)))
        else { throw ServiceError.remoteUnavailable("the other Mac can't be reached now") }
        let deadline = ContinuousClock.now + .seconds(15)
        while ContinuousClock.now < deadline {
            let acknowledged = state.withLock { $0.acknowledged.removeValue(forKey: id) }
            if let acknowledged {
                if let failure = acknowledged {
                    throw ServiceError.remoteUnavailable(failure)
                }
                return
            }
            try await Task.sleep(for: .milliseconds(100))
        }
        throw ServiceError.remoteUnavailable("the other Mac didn't confirm the answer")
    }

    func permissions() async throws -> AgentPermissions { throw Self.notHere }
    func grant(_ request: GrantRequest) async throws -> PermissionGrant { throw Self.notHere }
    func revoke(_ request: RevokeRequest) async throws -> Int { throw Self.notHere }
    func setClientProfile(_ request: ClientProfileRequest) async throws -> AgentPermissions { throw Self.notHere }
    func waitForApproval(_ id: ApprovalID, waiting wait: Duration) async throws -> ApprovalOutcome {
        throw Self.notHere
    }
    func machineAccess() async throws -> [MachineAccess] { throw Self.notHere }

    static let notHere = ServiceError.deviceNotAllowed("a paired Mac only lists and answers its questions")
}
