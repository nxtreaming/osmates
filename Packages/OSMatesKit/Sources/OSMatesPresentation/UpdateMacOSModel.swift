import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// Update macOS… for one running macOS machine: what Software Update offers it, then osmatesd's job that saves the
// machine and only then installs, with the account's password asked here when OSMates keeps none (ADR-0133). Closing
// the sheet leaves the job running: once softwareupdate runs, the install goes on in the guest.
@MainActor
@Observable
public final class UpdateMacOSModel {
    public enum Phase: Hashable, Sendable {
        case listing
        // What Software Update offers; its `update` is nil when the machine is up to date.
        case listed(MacOSUpdateResult)
        // OSMates keeps no password for the machine's account, which softwareupdate needs.
        case needsPassword(MacOSUpdateResult)
        case installing(MacOSUpdateResult)
        case finished(MacOSUpdateResult)
        case failed(Explanation)
    }

    public let machine: String
    public private(set) var phase: Phase = .listing
    // The job's last step, as osmatesd words it.
    public private(set) var progress: String?
    public var password = ""

    private let service: any VirtualMachineService
    private let jobs: any JobService
    private let poll: Duration

    public init(machine: String, service: any VirtualMachineService, jobs: any JobService, poll: Duration = .seconds(1))
    {
        self.machine = machine
        self.service = service
        self.jobs = jobs
        self.poll = poll
    }

    // The update the install takes: the one of the machine's own major, never an upgrade.
    public var offered: MacOSUpdateResult? {
        switch phase {
        case .listed(let result), .needsPassword(let result), .installing(let result), .finished(let result):
            result
        case .listing, .failed:
            nil
        }
    }

    public var canInstall: Bool {
        switch phase {
        case .listed(let result): result.update != nil
        case .needsPassword(let result): result.update != nil && !password.isEmpty
        default: false
        }
    }

    // Cancel and Update until the install begins, then Close alone, which Return and Escape both press.
    public var offersUpdate: Bool {
        switch phase {
        case .listing, .listed, .needsPassword: true
        case .installing, .finished, .failed: false
        }
    }

    public var isWorking: Bool {
        switch phase {
        case .listing, .installing: true
        default: false
        }
    }

    public func list() async {
        phase = .listing
        progress = nil
        switch await run(.updateMacOS(machine: machine, label: nil, install: false)) {
        case .done(let result): phase = .listed(result)
        case .failed(let explanation): phase = .failed(explanation)
        }
    }

    // The password goes to osmatesd's Keychain item for the machine first, which the install reads (ADR-0034).
    public func install() async {
        guard canInstall, let listed = offered, let update = listed.update else { return }
        if case .needsPassword = phase {
            do {
                try await service.setPassword(password, of: machine)
            } catch {
                phase = .failed(Explanation(error))
                return
            }
            password = ""
        }
        phase = .installing(listed)
        progress = nil
        switch await run(.updateMacOS(machine: machine, label: update.label, install: true)) {
        case .done(let result):
            phase = .finished(result)
        case .failed(let explanation) where explanation.code == ServiceError.EncodedCase.noPassword.rawValue:
            phase = .needsPassword(listed)
        case .failed(let explanation):
            phase = .failed(explanation)
        }
    }

    private enum Outcome {
        case done(MacOSUpdateResult)
        case failed(Explanation)
    }

    private func run(_ request: JobRequest) async -> Outcome {
        do {
            var status = try await jobs.startJob(request, media: nil)
            while !status.state.isFinal {
                status = try await jobs.job(status.id, waiting: poll)
                progress = status.progress?.message.description
            }
            if status.state == .succeeded, case .macOSUpdate(let result)? = status.result {
                return .done(result)
            }
            return .failed(
                status.failure?.explanation ?? Explanation(problem: "The update of \(machine) was cancelled."))
        } catch {
            return .failed(Explanation(error))
        }
    }
}
