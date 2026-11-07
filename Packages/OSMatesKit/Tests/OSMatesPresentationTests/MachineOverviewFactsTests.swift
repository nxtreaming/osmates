import Foundation
import OSMatesDomain
import OSMatesPresentation
import Testing

// What the Overview reads of a machine beside its row (ADR-0155).
struct MachineOverviewFactsTests {
    static let ssh = MachineOverviewFacts.SSH(command: "ssh dev", hostName: "dev", byName: true)

    static func entry(
        state: VirtualMachineState, ephemeral: Bool = false, outstanding: String? = nil, detail: String? = nil,
        failure: Explanation? = nil
    ) -> LibraryEntry {
        var configuration = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, network: nil,
            account: GuestAccount(user: "alex"), isEphemeral: ephemeral)
        if let outstanding {
            configuration.workspace = WorkspaceRecord(
                folder: "/Users/alex/src", guestPath: "/home/alex/src", isGitWorkTree: true, files: 1, bytes: 1,
                outstanding: outstanding)
        }
        let status = VirtualMachineStatus(
            id: configuration.id, name: "dev", state: state, workerProcessIdentifier: state.isFinal ? nil : 7,
            detail: detail, failure: failure)
        return LibraryEntry.items(
            from: LibraryListing(
                machines: [ListedMachine(status: status, configuration: configuration)], creations: []),
            templates: [])[0]
    }

    // osmatesd keeps a throwaway clone whose workspace's diff was not taken, and says why (ADR-0082 point 11).
    @Test func aKeptTemporaryMachineSaysWhy() {
        let reason = "it stopped without OSMates stopping it"
        let kept = MachineOverviewFacts(
            entry: Self.entry(state: .stopped, ephemeral: true, outstanding: reason), ssh: Self.ssh)
        #expect(kept.keptReason == reason)
        // Start and disc changes stay: osmatesd starts it, and its stop takes the diff out.
        #expect(kept.actions.allows(.start) && kept.actions.allows(.insertDisc) && kept.actions.allows(.delete))
        #expect(!kept.actions.allows(.restart) && !kept.actions.allows(.takeSnapshot))

        let running = MachineOverviewFacts(
            entry: Self.entry(state: .running, ephemeral: true, outstanding: reason), ssh: Self.ssh)
        #expect(running.keptReason == nil)
        let fresh = MachineOverviewFacts(entry: Self.entry(state: .stopped, ephemeral: true), ssh: Self.ssh)
        #expect(fresh.keptReason == nil && fresh.actions.allows(.start))
        let library = MachineOverviewFacts(entry: Self.entry(state: .stopped, outstanding: reason), ssh: Self.ssh)
        #expect(library.keptReason == nil)
    }

    // The failure's buttons are those the library performs (ADR-0104).
    @Test func aFailureKeepsTheLibrarysActions() {
        let failure = Explanation(
            problem: "dev could not start.", suggestion: "Try again.",
            actions: [.start(machine: "dev", withoutNetwork: true, queue: false), .shutDown(machine: "dev")],
            kind: .failed)
        let facts = MachineOverviewFacts(entry: Self.entry(state: .failed, failure: failure), ssh: Self.ssh)
        #expect(facts.failure?.actions == [.start(machine: "dev", withoutNetwork: true, queue: false)])
        #expect(facts.failure?.problem.description == "dev could not start.")
        #expect(MachineOverviewFacts(entry: Self.entry(state: .stopped), ssh: Self.ssh).failure == nil)
    }

    // Without an explanation, osmatesd's words for a failed or suspended machine show; with one, the explanation does.
    @Test func aFailureWithoutAnExplanationKeepsItsWords() {
        let exited = "The worker exited without reporting a final state."
        let failed = MachineOverviewFacts(entry: Self.entry(state: .failed, detail: exited), ssh: Self.ssh)
        #expect(failed.failure == nil && failed.failureDetail == exited)
        let refused = "dev's saved memory is unreadable."
        let suspended = MachineOverviewFacts(entry: Self.entry(state: .suspended, detail: refused), ssh: Self.ssh)
        #expect(suspended.failureDetail == refused)

        let explained = Explanation(problem: "dev could not start.", suggestion: nil, kind: .failed)
        let both = MachineOverviewFacts(
            entry: Self.entry(state: .failed, detail: exited, failure: explained), ssh: Self.ssh)
        #expect(both.failure?.problem.description == "dev could not start." && both.failureDetail == nil)
        let paused = MachineOverviewFacts(entry: Self.entry(state: .paused, detail: "Waiting."), ssh: Self.ssh)
        #expect(paused.failureDetail == nil)
    }

    // Another machine's info is not this one's.
    @Test func takesOnlyItsOwnInfo() {
        let entry = Self.entry(state: .stopped)
        let other = MachineInfo(status: VirtualMachineStatus(id: VirtualMachineID(), name: "other", state: .stopped))
        #expect(MachineOverviewFacts(entry: entry, info: other, ssh: Self.ssh).info == nil)
        let own = MachineInfo(status: VirtualMachineStatus(id: entry.id, name: "dev", state: .stopped))
        #expect(MachineOverviewFacts(entry: entry, info: own, ssh: Self.ssh).info == own)
    }
}
