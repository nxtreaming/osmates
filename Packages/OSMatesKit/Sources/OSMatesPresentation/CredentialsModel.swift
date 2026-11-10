import Foundation
import OSMatesApplication
import OSMatesDomain
import Observation

// A value passes through `add` and `change` to osmatesd, and nothing here keeps it (ADR-0160, ADR-0107 point 17).
@MainActor
@Observable
public final class CredentialsModel {
    public struct Timing: Sendable {
        // How often the list reads osmatesd again while it shows, for a change from the command line.
        public var refresh: Duration

        public init(refresh: Duration = .seconds(5)) {
            self.refresh = refresh
        }
    }

    public enum Selection: Hashable, Sendable {
        case credential(CredentialID)
        case grant(CredentialID, machine: VirtualMachineID)

        public var credential: CredentialID {
            switch self {
            case .credential(let id), .grant(let id, _): id
            }
        }
    }

    // A grant now: a timed grant past its end has expired, whatever the listing said when osmatesd made it.
    public enum GrantState: Hashable, Sendable {
        case until(Date)
        case untilStop
        case always
        case expired(Date)
        case endedAtStop(Date)
    }

    public struct GrantRow: Identifiable, Hashable, Sendable {
        public var credential: CredentialSummary
        public var grant: CredentialGrantSummary
        public var state: GrantState

        public var id: Selection {
            .grant(credential.id, machine: grant.machineID)
        }

        public var isActive: Bool {
            switch state {
            case .until, .untilStop, .always: true
            case .expired, .endedAtStop: false
            }
        }
    }

    // A change made from the list that failed, which the window's alert words as a RecoverableFailure (ADR-0104).
    public struct Failure: Identifiable, Sendable {
        public enum Action: Hashable, Sendable {
            case revoke, revokeEverywhere, remove, trust, removeTrust
        }

        public let id = UUID()
        public var action: Action
        public var credential: String?
        public var machine: String?
        public var error: any Error
    }

    public private(set) var credentials: [CredentialSummary] = []
    public private(set) var isLoaded = false
    // Why the last read failed: with Try Again before the first, and above the rows it left after.
    public private(set) var problem: (any Error)?
    public var failure: Failure?
    // The Machine picker's choice; nil is every machine.
    public var machine: VirtualMachineID?
    public var search = ""
    // Machines whose guest is asked about the authority, and the last answer each gave here (ADR-0160 point 7).
    public private(set) var trusting: Set<VirtualMachineID> = []
    public private(set) var trustAnswers: [VirtualMachineID: GuestTrustState] = [:]
    @ObservationIgnored private let service: any CredentialService
    @ObservationIgnored private let now: @Sendable () -> Date
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private var reads = 0

    public init(
        service: any CredentialService, now: @escaping @Sendable () -> Date = { .now }, timing: Timing = Timing()
    ) {
        self.service = service
        self.now = now
        self.timing = timing
    }

    // MARK: - Reading

    // The list takes only the latest read, so a slow one never puts back what a later one replaced.
    public func load() async {
        reads += 1
        let read = reads
        do {
            let credentials = try await service.credentials()
            guard read == reads else { return }
            if credentials != self.credentials {
                self.credentials = credentials
            }
            problem = nil
            isLoaded = true
        } catch {
            if read == reads {
                problem = error
            }
        }
    }

    // A change from the command line comes with no event, so the list reads again while it shows.
    public func follow() async {
        while !Task.isCancelled {
            await load()
            try? await Task.sleep(for: timing.refresh)
        }
    }

    public func credential(_ id: CredentialID) -> CredentialSummary? {
        credentials.first { $0.id == id }
    }

    public func row(_ selection: Selection?) -> GrantRow? {
        guard case .grant(let id, let machine)? = selection, let credential = credential(id),
            let grant = credential.grants.first(where: { $0.machineID == machine })
        else { return nil }
        return GrantRow(credential: credential, grant: grant, state: state(of: grant))
    }

    public func state(of grant: CredentialGrantSummary) -> GrantState {
        if let ended = grant.ended {
            switch ended.reason {
            case .expired: return .expired(ended.at)
            case .machineStopped: return .endedAtStop(ended.at)
            }
        }
        switch grant.expiry {
        case .at(let end): return end > now() ? .until(end) : .expired(end)
        case .machineStop: return .untilStop
        case .never: return .always
        }
    }

    // The search also matches the variable, the hosts and the names of the machines it is granted to.
    public func listed(matching search: String) -> [CredentialSummary] {
        let query = SearchQuery(search)
        return credentials.compactMap { credential in
            var shown = credential
            if let machine {
                shown.grants = credential.grants.filter { $0.machineID == machine }
                guard !shown.grants.isEmpty else { return nil }
            }
            let words =
                [credential.name, credential.variable] + credential.uses.map { $0.host.description as String? }
                + shown.grants.map { $0.machine as String? }
            return query.matches(words) ? shown : nil
        }
    }

    public func rows(of credential: CredentialSummary) -> [GrantRow] {
        credential.grants.map { GrantRow(credential: credential, grant: $0, state: state(of: $0)) }
    }

    public func granted(on machine: VirtualMachineID) -> [GrantRow] {
        credentials.flatMap { credential in
            credential.grants.filter { $0.machineID == machine }.map {
                GrantRow(credential: credential, grant: $0, state: state(of: $0))
            }
        }
    }

    // The Machine picker's choices: the library's machines, then the others a grant names.
    public func machineFilter(library: [(id: VirtualMachineID, name: String)]) -> MachineFilter {
        let listed = Set(library.map(\.id))
        var others: [VirtualMachineID: String] = [:]
        for grant in credentials.flatMap(\.grants) where !listed.contains(grant.machineID) {
            others[grant.machineID] = grant.machine
        }
        return MachineFilter(
            library: library, audited: others.map { AuditedMachine(id: $0.key, names: [$0.value]) })
    }

    // MARK: - Editors

    public func editor(changing id: CredentialID) -> CredentialEditor? {
        credential(id).map(CredentialEditor.init(changing:))
    }

    public func grantEditor(credential: CredentialID? = nil, machine: VirtualMachineID? = nil)
        -> CredentialGrantEditor
    {
        if let credential, let machine,
            let grant = self.credential(credential)?.grants.first(where: {
                $0.machineID == machine
            })
        {
            return CredentialGrantEditor(renewing: grant, of: credential)
        }
        return CredentialGrantEditor(credential: credential, machine: machine)
    }

    public func renews(_ editor: CredentialGrantEditor) -> Bool {
        guard let credential = editor.credential.flatMap(credential), let machine = editor.machine else { return false }
        return credential.grants.contains { $0.machineID == machine }
    }

    // MARK: - Changes

    // `value` goes to osmatesd as the command line's standard input does; a refusal stays in the editor.
    public func add(_ editor: inout CredentialEditor, value: String) async -> Bool {
        do {
            let request: CredentialRequest
            do {
                request = try editor.request()
            } catch {
                throw ServiceError.invalidCredential(error.description)
            }
            let added = try await service.addCredential(request, value: Data(value.utf8))
            editor.problem = nil
            take(added)
            return true
        } catch {
            editor.problem = Explanation(error)
            return false
        }
    }

    // A change of hosts or places, or one that replaces the value, sends `value`; any other sends none.
    public func change(_ editor: inout CredentialEditor, value: String) async -> Bool {
        do {
            let change: CredentialChange
            do {
                change = try editor.change()
            } catch {
                throw ServiceError.invalidCredential(error.description)
            }
            let changed = try await service.changeCredential(
                named: editor.name, change, value: change.value ? Data(value.utf8) : nil)
            editor.problem = nil
            take(changed)
            return true
        } catch {
            editor.problem = Explanation(error)
            return false
        }
    }

    public func grant(_ editor: inout CredentialGrantEditor) async -> Bool {
        guard let credential = editor.credential.flatMap(credential), let machine = editor.machine else { return false }
        do {
            let granted = try await service.grantCredential(
                CredentialGrantRequest(
                    credential: credential.name, machine: machine.description, lifetime: editor.length.lifetime,
                    includesClones: editor.includesClones))
            editor.problem = nil
            take(granted)
            return true
        } catch {
            editor.problem = Explanation(error)
            return false
        }
    }

    public func revoke(_ id: CredentialID, on machine: VirtualMachineID) async {
        guard let credential = credential(id) else { return }
        let name = credential.grants.first { $0.machineID == machine }?.machine
        do {
            take(try await service.revokeCredential(named: credential.name, from: .machine(machine.description)))
        } catch {
            failure = Failure(action: .revoke, credential: credential.name, machine: name, error: error)
            await load()
        }
    }

    public func revokeEverywhere(_ id: CredentialID) async {
        guard let credential = credential(id) else { return }
        do {
            take(try await service.revokeCredential(named: credential.name, from: .all))
        } catch {
            failure = Failure(action: .revokeEverywhere, credential: credential.name, error: error)
            await load()
        }
    }

    // osmatesd revokes it on every machine first, then deletes the Keychain's item.
    public func remove(_ id: CredentialID) async {
        guard let credential = credential(id) else { return }
        do {
            _ = try await service.removeCredential(named: credential.name)
            credentials.removeAll { $0.id == id }
        } catch {
            failure = Failure(action: .remove, credential: credential.name, error: error)
        }
        await load()
    }

    // A macOS guest's administrator approves at its screen (ADR-0160 point 7).
    public func trust(on machine: VirtualMachineID, named name: String, remove: Bool) async {
        guard !trusting.contains(machine) else { return }
        trusting.insert(machine)
        defer { trusting.remove(machine) }
        do {
            trustAnswers[machine] = try await service.trustCredentialAuthority(
                on: machine.description, remove: remove)
        } catch {
            failure = Failure(action: remove ? .removeTrust : .trust, machine: name, error: error)
        }
    }

    private func take(_ summary: CredentialSummary) {
        if let index = credentials.firstIndex(where: { $0.id == summary.id }) {
            credentials[index] = summary
        } else {
            credentials.append(summary)
            credentials.sort { $0.name < $1.name }
        }
        isLoaded = true
    }
}
