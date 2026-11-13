import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0199: a clone starts without a security key, whose passkeys a copy would share; turning the key off erases
// them.
extension MachineLibraryTests {
    @Test func clonesHaveNoSecurityKey() async throws {
        let library = onA()
        var source = try await machine(lastRanOn: FakeInstalledApp.a, in: library)
        source = try await library.record(.securityKey(true), for: source)
        #expect(source.securityKey == true)
        let snapshot = try await snapshot(of: source, in: library)

        let clone = try await library.clone(
            source, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        let ofSnapshot = try await library.clone(
            source, files: library.snapshotFiles(snapshot, of: source), snapshot: snapshot, as: "kept",
            isEphemeral: false, owner: nil)

        for (clone, name) in [(clone, "copy"), (ofSnapshot, "kept")] {
            #expect(clone.securityKey == nil, "\(name)")
            #expect(try await library.machine(named: name).securityKey == nil, "\(name)")
        }
        #expect(await store.removedSecurityKeys.isEmpty)
    }

    @Test func turningTheKeyOffErasesIt() async throws {
        let library = onA()
        var source = try await machine(lastRanOn: FakeInstalledApp.a, in: library)
        source = try await library.record(.securityKey(true), for: source)
        #expect(await store.removedSecurityKeys.isEmpty)
        source = try await library.record(.securityKey(false), for: source)
        #expect(source.securityKey == nil)
        #expect(await store.removedSecurityKeys == [source.id])
    }
}

// The key is the person's setting: an agent's gate refuses turning it on or off, which would erase its passkeys.
extension AgentGateTests {
    @Test func anAgentCannotTurnTheSecurityKeyOnOrOff() async throws {
        let gate = world.gate(try await world.session())
        for change in [MachineSettingChange.securityKey(true), .securityKey(false)] {
            do {
                _ = try await gate.change(change, of: "dev")
                Issue.record("The agent changed \(change).")
            } catch ServiceError.notPermitted(let denial) {
                #expect(denial.reason == .personOnly, "\(denial)")
            }
        }
    }
}
