import Foundation
import OSMatesDomain
import Synchronization

// Saves a running library macOS machine while Software Update offers it an update that restarts it, and runs Update
// macOS…: a snapshot first, then the install, never the install without it (ADR-0133). No documented signal says an
// update is about to install, so both triggers are OSMates' own.
public actor MacOSUpdates: MachineEventSink {
    public struct Timing: Sendable {
        public var tick: Duration
        // The install's wait through the restart, and how long a softwareupdate that exits 0 has to restart.
        public var installWait: GuestWait
        public var restartWait: Duration
        public var poll: Duration

        public init(
            tick: Duration = .seconds(60), installWait: GuestWait = MacOSUpdateSchedule.installWait,
            restartWait: Duration = MacOSUpdateSchedule.restartWait, poll: Duration = .seconds(5)
        ) {
            self.tick = tick
            self.installWait = installWait
            self.restartWait = restartWait
            self.poll = poll
        }
    }

    public typealias Progress = @Sendable (HostText) async -> Void
    public typealias Output = @Sendable (GuestOutputStream, Data) async throws -> Void

    // The last lines kept of a failed install.
    static let failedLines = 10
    static let maximumLine = 512

    private let supervisor: VirtualMachineSupervisor
    private let library: MachineLibrary
    // None while an update of OSMates drains (ADR-0093 point 7).
    private let gate: UpdateGate
    private let timing: Timing
    private let now: @Sendable () -> Date
    private let log: @Sendable (String) -> Void
    // A Debug osmatesd's catalog in place of every guest's listing, for a guest that Software Update offers nothing.
    private let simulatedListing: @Sendable () -> Data?
    // Each run's agent connection and its last loss, as the supervisor's events say; the sink takes them without
    // waiting.
    private let connections = Mutex(Connections())
    // The connection whose version was read.
    private var versionRead: [VirtualMachineID: Date] = [:]
    private var listFailedAt: [VirtualMachineID: Date] = [:]
    private var saveFailedAt: [VirtualMachineID: Date] = [:]
    // The last save from each machine's running version, beside the manifests' dates, which a restart reads.
    private var savedAt: [VirtualMachineID: (version: MacOSVersion, at: Date)] = [:]
    // Machines Update macOS… works on, which the watch leaves alone.
    private var updating: Set<VirtualMachineID> = []

    // Numbered, so that a loss and a new connection within one tick of the clock still differ.
    struct Connection: Equatable, Sendable {
        var number: Int
        var at: Date
        var lostAt: Date?
    }

    struct Connections: Sendable {
        var machines: [VirtualMachineID: Connection] = [:]
        var count = 0

        mutating func connect(_ id: VirtualMachineID, at date: Date) -> Connection {
            count += 1
            let connection = Connection(number: count, at: date)
            machines[id] = connection
            return connection
        }

        // One osmatesd did not hear, as for a machine already running when it started.
        mutating func known(_ id: VirtualMachineID, at date: Date) -> Connection {
            machines[id] ?? connect(id, at: date)
        }
    }

    public init(
        supervisor: VirtualMachineSupervisor, library: MachineLibrary, gate: UpdateGate = UpdateGate(),
        timing: Timing = Timing(), now: @escaping @Sendable () -> Date = { .now },
        log: @escaping @Sendable (String) -> Void = { _ in },
        simulatedListing: @escaping @Sendable () -> Data? = { nil }
    ) {
        self.simulatedListing = simulatedListing
        self.supervisor = supervisor
        self.library = library
        self.gate = gate
        self.timing = timing
        self.now = now
        self.log = log
    }

    public nonisolated func note(_ event: VirtualMachineEvent) {
        let at = now()
        connections.withLock { connections in
            switch event.kind {
            case .agentConnected:
                _ = connections.connect(event.machine, at: at)
            case .agentLost:
                connections.machines[event.machine]?.lostAt = at
            case .deleted:
                connections.machines[event.machine] = nil
            case .state(let state, _) where state.isFinal || state == .starting:
                connections.machines[event.machine] = nil
            default:
                break
            }
        }
    }

    // Until cancelled.
    public func run() async {
        while !Task.isCancelled {
            await check(now: now())
            try? await Task.sleep(for: timing.tick)
        }
    }

    // MARK: - The watch

    public func check(now: Date) async {
        guard gate.allowsAutomaticSnapshots else { return }
        let machines = (try? await library.machines()) ?? []
        for machine in machines where Self.watches(machine) && !updating.contains(machine.id) {
            // A machine in a worker of another build has no state here (ADR-0093 point 14).
            guard await supervisor.state(of: machine.id)?.state == .running,
                let connectedAt = await connection(of: machine, now: now)
            else { continue }
            await watch(machine, connectedAt: connectedAt, now: now)
        }
        let ids = Set(machines.map(\.id))
        versionRead = versionRead.filter { ids.contains($0.key) }
        listFailedAt = listFailedAt.filter { ids.contains($0.key) }
        saveFailedAt = saveFailedAt.filter { ids.contains($0.key) }
        savedAt = savedAt.filter { ids.contains($0.key) }
    }

    // A machine already running when osmatesd started had its connection unheard: its agent answering now counts as
    // one, which the 30 minute floor keeps from listing again soon.
    private func connection(of machine: MachineConfiguration, now: Date) async -> Date? {
        if let known = connections.withLock({ $0.machines[machine.id] }) {
            return known.lostAt == nil ? known.at : nil
        }
        guard (try? await supervisor.waitForGuestAgent(of: machine.id, upTo: .zero))?.agent != nil else { return nil }
        return connections.withLock { $0.known(machine.id, at: now) }.at
    }

    private func watch(_ machine: MachineConfiguration, connectedAt: Date, now: Date) async {
        guard var record = await version(of: machine, connectedAt: connectedAt, now: now) else { return }
        if MacOSUpdateSchedule.listingDue(
            connectedAt: connectedAt, listedAt: record.listedAt, failedAt: listFailedAt[machine.id], now: now)
        {
            do {
                let items = try await list(machine)
                record = record.listed(MacOSUpdateChoice(items, current: record.version), at: now)
                try await supervisor.recordMacOS(record, of: machine.id)
                listFailedAt[machine.id] = nil
            } catch {
                listFailedAt[machine.id] = now
                log("\(machine.name)'s macOS updates could not be listed: \(AutomaticSave.reason(error))")
                return
            }
        }
        guard let offer = record.offer else { return }
        let snapshots = (try? await library.snapshots(of: machine)) ?? []
        let lastSaved = [
            Self.saves(in: snapshots, from: record.version).last?.createdAt,
            savedAt[machine.id].flatMap { $0.version == record.version ? $0.at : nil },
        ].compactMap(\.self).max()
        guard
            MacOSUpdateSchedule.savingDue(
                offer: offer, lastSaved: lastSaved, failedAt: saveFailedAt[machine.id], now: now)
        else { return }
        let mark = MacOSUpdateMark(from: record.version, to: offer.update, upgrade: offer.upgrade, requested: false)
        switch await AutomaticSave.take(machine, origin: .beforeMacOSUpdate(mark), on: supervisor) {
        case .saved(let snapshot):
            saveFailedAt[machine.id] = nil
            savedAt[machine.id] = (record.version, now)
            log("\(machine.name) was saved as \"\(snapshot.name)\" (\(snapshot.id)) \(mark.reason).")
        case .failed(let error):
            saveFailedAt[machine.id] = now
            await supervisor.announce(
                .macOSUpdateNotSaved(offered: offer.update ?? offer.upgrade, reason: AutomaticSave.reason(error)),
                for: machine)
        }
    }

    // Read once a connection.
    private func version(of machine: MachineConfiguration, connectedAt: Date, now: Date) async -> MacOSRecord? {
        guard versionRead[machine.id] != connectedAt else { return machine.macOS }
        let info: GuestInfo
        do {
            info = try await supervisor.guestInfo(of: machine.id)
        } catch {
            return nil
        }
        versionRead[machine.id] = connectedAt
        guard let version = MacOSVersion(operatingSystem: info.operatingSystem) else {
            log("\(machine.name)'s guest agent reports no macOS version it can read.")
            return nil
        }
        let record = await reported(version, of: machine, now: now)
        do {
            try await supervisor.recordMacOS(record, of: machine.id)
        } catch {
            log("\(machine.name)'s macOS record could not be written: \(error)")
        }
        return record
    }

    // Another version than the recorded one is a change OSMates did not make, which names the newest save from the
    // version before; the record keeps that save as the way back, which retention spares (ADR-0133).
    private func reported(_ version: MacOSVersion, of machine: MachineConfiguration, now: Date) async -> MacOSRecord {
        guard let recorded = machine.macOS else { return MacOSRecord(version: version, reportedAt: now) }
        guard recorded.version != version else { return recorded.reported(version, at: now) }
        let snapshots = (try? await library.snapshots(of: machine)) ?? []
        let wayBack = Self.saves(in: snapshots, from: recorded.version).last.map(SnapshotReference.init)
        await supervisor.announce(.macOSChanged(from: recorded.version, to: version, wayBack: wayBack), for: machine)
        return recorded.reported(version, at: now, wayBack: wayBack)
    }

    private func list(_ machine: MachineConfiguration) async throws -> [SoftwareUpdateItem] {
        if let simulated = simulatedListing() {
            log("\(machine.name)'s macOS updates are the simulated listing.")
            return SoftwareUpdateListing.parse(simulated)
        }
        let result = try await supervisor.run(SoftwareUpdateCommand.list, in: machine.id, machine: machine.name)
        guard result.exitCode == 0, !result.timedOut else {
            let said = String(decoding: result.standardError.suffix(GuestText.maximumReason), as: UTF8.self)
            let ended = result.timedOut ? "did not end within 3 minutes" : "exited with \(result.exitCode ?? -1)"
            throw ServiceError.macOSUpdate(
                machine: machine.name,
                .listingFailed(GuestText.printable("softwareupdate \(ended)" + (said.isEmpty ? "" : ": \(said)"))))
        }
        return SoftwareUpdateListing.parse(result.standardOutput)
    }

    // Oldest first.
    static func saves(in snapshots: [SnapshotRecord], from version: MacOSVersion) -> [SnapshotRecord] {
        snapshots.filter { $0.origin.macOSUpdate?.from == version }.sorted { $0.createdAt < $1.createdAt }
    }

    static func watches(_ machine: MachineConfiguration) -> Bool {
        machine.operatingSystem == .macOS && !machine.isEphemeral && !machine.isTemplate
    }

    // MARK: - Update macOS…

    // Lists, and with `install` saves the machine and has macOS install the update; a save that fails installs
    // nothing. The password goes on softwareupdate's standard input and nowhere else.
    public func update(
        machine name: String, label: String?, install: Bool, progress: @escaping Progress = { _ in },
        output: @escaping Output = { _, _ in }
    ) async throws -> MacOSUpdateResult {
        let machine = try await library.machine(named: name)
        guard machine.operatingSystem == .macOS else { throw ServiceError.macOSUpdate(machine: name, .notMacOS) }
        guard !machine.isEphemeral else { throw ServiceError.macOSUpdate(machine: name, .temporary) }
        guard let status = await supervisor.state(of: machine.id), status.state == .running else {
            if let status = await supervisor.state(of: machine.id), status.state == .paused {
                throw ServiceError.machinePaused(
                    machine.name, status.detail ?? "it waits for its host", reason: status.pauseReason)
            }
            throw ServiceError.machineNotRunning(name)
        }
        guard updating.insert(machine.id).inserted else { throw ServiceError.macOSUpdate(machine: name, .updating) }
        defer { updating.remove(machine.id) }
        guard (try? await supervisor.waitForGuestAgent(of: machine.id, upTo: .zero))?.agent != nil else {
            throw ServiceError.macOSUpdate(machine: name, .noAgent)
        }
        guard
            let version = MacOSVersion(operatingSystem: try await supervisor.guestInfo(of: machine.id).operatingSystem)
        else { throw ServiceError.macOSUpdate(machine: name, .versionUnknown) }
        let date = now()
        _ = connections.withLock { $0.known(machine.id, at: date) }

        await progress("Checking for macOS updates in \(host: name)")
        let items = try await list(machine)
        let found = MacOSUpdateChoice(items, current: version)
        let record = await reported(version, of: machine, now: date).listed(found, at: date)
        try? await supervisor.recordMacOS(record, of: machine.id)
        var choice = found
        if let label {
            guard let item = items.first(where: { $0.label == label }) else {
                throw ServiceError.macOSUpdate(machine: name, .noSuchUpdate(label: label))
            }
            if let major = item.version?.major, major > version.major {
                throw ServiceError.macOSUpdate(machine: name, .upgrade(title: item.title, major: major))
            }
            guard item.restarts else { throw ServiceError.macOSUpdate(machine: name, .notASystemUpdate(item.title)) }
            choice.update = item
        }
        var result = MacOSUpdateResult(
            machine: name, version: version, items: items, update: choice.update, upgrade: choice.upgrade)
        guard install, let update = choice.update else { return result }

        // The account whose password the Keychain keeps, which the machine's set-up made and so owns its volume.
        let account = machine.account.user
        guard !account.isEmpty else { throw ServiceError.macOSUpdate(machine: name, .noAccount) }
        guard let password = try await library.password(of: machine) else {
            throw ServiceError.noPassword(machine: name)
        }
        let mark = MacOSUpdateMark(
            from: version, to: update.version, upgrade: choice.upgrade?.version, requested: true)
        await progress("Saving \(host: name) as snapshot \"\(host: mark.snapshotName)\"")
        let snapshot: SnapshotRecord
        switch await AutomaticSave.take(machine, origin: .beforeMacOSUpdate(mark), on: supervisor) {
        case .saved(let saved):
            snapshot = saved
        case .failed(let error):
            throw ServiceError.macOSUpdate(machine: name, .notSaved(AutomaticSave.reason(error)))
        }
        result.snapshot = snapshot
        result.account = account
        savedAt[machine.id] = (version, now())
        log("\(name) was saved as \"\(snapshot.name)\" (\(snapshot.id)) \(mark.reason).")
        await progress(
            "Installing \(guest: update.title) in \(host: name) after snapshot \"\(host: snapshot.name)\" "
                + "(\(host: snapshot.id.uuidString)); macOS restarts the machine to finish")
        await supervisor.markUpdatingMacOS(machine.id, true)
        do {
            result.outcome = try await installed(
                update, in: machine, as: account, password: password, snapshot: snapshot, from: version,
                progress: progress, output: output)
        } catch {
            await supervisor.markUpdatingMacOS(machine.id, false)
            throw error
        }
        await supervisor.markUpdatingMacOS(machine.id, false)
        return result
    }

    private func installed(
        _ update: SoftwareUpdateItem, in machine: MachineConfiguration, as account: String, password: String,
        snapshot: SnapshotRecord, from version: MacOSVersion, progress: @escaping Progress, output: @escaping Output
    ) async throws -> MacOSUpdateOutcome {
        let started = connections.withLock { $0.known(machine.id, at: now()) }
        let lines = InstallLines(password: password)
        let followed = try await supervisor.startFollowing(
            SoftwareUpdateCommand.install(update.label, account: account), in: machine.id, machine: machine.name,
            rule: timing.installWait)
        do {
            async let feeding: Void = Self.feed(followed, Data((password + "\n").utf8))
            async let standardOutput: Void = followed.receiveOutput(.standardOutput) { data in
                try await output(.standardOutput, lines.take(data))
            }
            async let standardError: Void = followed.receiveOutput(.standardError) { data in
                try await output(.standardError, lines.take(data))
            }
            _ = try await (feeding, standardOutput, standardError)
            let state = try await followed.waitForExit()
            await followed.releaseWhenAnswered()
            guard state.exitCode == 0 else {
                throw ServiceError.macOSUpdate(
                    machine: machine.name,
                    .installFailed(
                        exitCode: state.exitCode, lines: lines.last(Self.failedLines), account: account,
                        snapshot: snapshot.name, snapshotID: snapshot.id))
            }
            guard try await restarts(machine, since: started) else { return .notRestarted }
        } catch ServiceError.guestProcessLost, ServiceError.noSuchGuestProcess, ServiceError.guestAgentStalled {
            // The restart took softwareupdate with it.
        }
        await progress("Waiting for macOS in \(host: machine.name) to come back from its restart")
        do {
            try await supervisor.waitForGuest(machine.id, rule: timing.installWait)
        } catch {
            if await supervisor.state(of: machine.id)?.state != .running { return .shutDown }
            return .notBack
        }
        let info = try await supervisor.guestInfo(of: machine.id)
        guard let after = MacOSVersion(operatingSystem: info.operatingSystem), after != version else {
            return .unchanged
        }
        return .updated(to: after)
    }

    // The agent's connection ends or comes again with the restart, or the run ends; false when none came in time.
    private func restarts(_ machine: MachineConfiguration, since started: Connection) async throws -> Bool {
        let deadline = ContinuousClock.now + timing.restartWait
        while ContinuousClock.now < deadline {
            if connections.withLock({ $0.machines[machine.id] }) != started { return true }
            try await Task.sleep(for: timing.poll)
        }
        return false
    }

    private static func feed(_ followed: FollowedProcess, _ input: Data) async throws {
        var pending: Data? = input
        try await followed.sendInput {
            defer { pending = nil }
            return pending
        }
    }
}

// softwareupdate's lines as the job's output: each within 512 bytes, one that holds the password left out, and the
// last ones kept for a failure's words.
final class InstallLines: Sendable {
    private struct State {
        var partial = Data()
        var kept: [String] = []
    }

    private let password: String
    private let state = Mutex(State())

    init(password: String) {
        self.password = password
    }

    func take(_ data: Data) -> Data {
        state.withLock { state in
            state.partial.append(data)
            var out = Data()
            var lines: [String] = []
            while let end = state.partial.firstIndex(of: 0x0A) {
                lines.append(String(decoding: state.partial[state.partial.startIndex..<end], as: UTF8.self))
                state.partial.removeSubrange(state.partial.startIndex...end)
            }
            // A line that never ends is cut where it reached the bound.
            if state.partial.count > MacOSUpdates.maximumLine {
                lines.append(String(decoding: state.partial, as: UTF8.self))
                state.partial.removeAll()
            }
            for line in lines.map(shown) {
                state.kept = Array((state.kept + [line]).suffix(MacOSUpdates.failedLines))
                out.append(Data((line + "\n").utf8))
            }
            return out
        }
    }

    func last(_ count: Int) -> [String] {
        state.withLock { Array($0.kept.suffix(count)) }
    }

    private func shown(_ line: String) -> String {
        guard !password.isEmpty, !line.contains(password) else { return "(a line with the password, left out)" }
        return GuestText.cut(GuestText.printable(line), maximumBytes: MacOSUpdates.maximumLine).text
    }
}
