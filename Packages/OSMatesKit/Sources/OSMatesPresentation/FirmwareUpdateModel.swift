import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// The Hardware pane's firmware update of a Windows machine (ADR-0172); the settings model hands it each MachineInfo it
// loads.
@MainActor
@Observable
public final class FirmwareUpdateModel {
    public enum Availability: Hashable, Sendable {
        case canUpdate
        // Running or paused.
        case stopFirst
        // Its saved memory ran the firmware it has (ADR-0064).
        case suspended
        // A job updates its firmware, or compacts, grows or moves it.
        case busy(JobID)
        // Not loaded, or not a Windows machine of the library that stays.
        case unavailable
    }

    public let machine: VirtualMachineID
    public private(set) var info: MachineInfo?
    // A refusal before the job, the service's error, or the job's failure, with the actions it offers.
    public private(set) var problem: (any Error)?
    public private(set) var job: JobID?
    public private(set) var progress: JobProgress?
    public private(set) var result: FirmwareUpdateResult?

    private let jobs: any JobService
    private let poll: Duration
    private var following: Task<Void, Never>?
    private var isStarting = false

    public init(machine: VirtualMachineID, jobs: any JobService, poll: Duration = .seconds(1)) {
        self.machine = machine
        self.jobs = jobs
        self.poll = poll
    }

    // The section shows for a Windows machine, whose firmware OSMates updates.
    public var isOffered: Bool {
        guard let configuration = info?.configuration else { return false }
        return configuration.operatingSystem == .windows && !configuration.isEphemeral && !configuration.isTemplate
    }

    public var current: FirmwareRecord? {
        info?.configuration?.firmware
    }

    // The build a new machine gets, when the image cache has another than this machine's.
    public var offered: String? {
        info?.firmwareOffered
    }

    public var availability: Availability {
        guard let info, isOffered else { return .unavailable }
        if let job = info.firmwareUpdate ?? info.diskGrowth ?? info.compaction ?? info.move { return .busy(job) }
        if !info.status.state.isFinal { return .stopFirst }
        if info.status.state == .suspended { return .suspended }
        return .canUpdate
    }

    public var isUpdating: Bool {
        isStarting || following != nil
    }

    public var explanation: Explanation? {
        problem.map(Explanation.init)
    }

    public func update(_ info: MachineInfo) {
        self.info = info
        if let job = info.firmwareUpdate, following == nil {
            follow(job)
        }
    }

    // Until the job ends.
    public func start(withoutAgent: Bool) async {
        guard !isUpdating, availability == .canUpdate, let name = info?.configuration?.name else { return }
        isStarting = true
        problem = nil
        result = nil
        do {
            let status = try await jobs.startJob(.updateFirmware(machine: name, withoutAgent: withoutAgent))
            follow(status.id)
        } catch {
            problem = error
        }
        isStarting = false
        await following?.value
    }

    public func cancel() async {
        guard let job else { return }
        do {
            try await jobs.cancelJob(job)
        } catch {
            problem = error
        }
    }

    // A failure's way back: the snapshot taken before the update, which holds the old firmware.
    public func revert(to snapshot: SnapshotReference) async {
        guard let name = info?.configuration?.name else { return }
        problem = nil
        do {
            let status = try await jobs.startJob(.revert(machine: name, snapshot: snapshot.id.uuidString))
            _ = try await finish(status.id)
        } catch {
            problem = error
        }
    }

    // A failure's start, as the person would from the library, with the machine's window.
    public func startMachine() async {
        guard let name = info?.configuration?.name else { return }
        problem = nil
        do {
            let status = try await jobs.startJob(.startMachine(name: name, readiness: .running))
            _ = try await finish(status.id)
        } catch {
            problem = error
        }
    }

    private func finish(_ id: JobID) async throws -> JobStatus {
        while true {
            let status = try await jobs.job(id, waiting: poll)
            guard status.state.isFinal else { continue }
            if status.state == .failed {
                problem = status.failure
            }
            return status
        }
    }

    // An update started here or elsewhere, as by `osmates vm update-firmware`, until it ends.
    private func follow(_ id: JobID) {
        job = id
        progress = nil
        following = Task { [weak self, jobs, poll] in
            var status: JobStatus?
            while !Task.isCancelled {
                guard let current = try? await jobs.job(id, waiting: poll) else { break }
                status = current
                guard self?.job == id else { return }
                self?.progress = current.progress
                if current.state.isFinal { break }
            }
            self?.end(status, of: id)
        }
    }

    // Only the job the section follows ends what it shows.
    private func end(_ status: JobStatus?, of id: JobID) {
        guard job == id else { return }
        following = nil
        job = nil
        progress = nil
        switch status?.state {
        case .succeeded:
            if case .firmwareUpdate(let update) = status?.result {
                result = update
            }
        case .failed:
            problem = status?.failure
        case .cancelled, .running, nil:
            break
        }
    }
}
