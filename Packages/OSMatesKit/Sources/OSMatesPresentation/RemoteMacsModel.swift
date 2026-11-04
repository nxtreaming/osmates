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
            followers[mac.id] = Following(
                events: Task { [weak self] in await self?.follow(id, questions: questions) }, questions: model.follow())
        }
    }

    // One events connection at a time, again after a wait that grows while the Mac can't be reached.
    private func follow(_ id: RemoteDeviceID, questions: RemoteQuestions) async {
        var wait = timing.retry
        while !Task.isCancelled {
            do {
                let channel = try await connect(RemoteMacRequest(mac: id.rawValue, route: .events))
                questions.attach(channel)
                update(id) { $0.problem = nil }
                for await line in channel.lines {
                    guard let event = try? DeviceFrames.event(line) else { break }
                    wait = timing.retry
                    take(event, from: id, questions: questions)
                }
                channel.close()
                questions.detach()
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

    private func take(_ event: DeviceEvent, from id: RemoteDeviceID, questions: RemoteQuestions) {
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
        }
    }

    private func update(_ id: RemoteDeviceID, _ body: (inout Mac) -> Void) {
        guard let index = macs.firstIndex(where: { $0.id == id }) else { return }
        body(&macs[index])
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
