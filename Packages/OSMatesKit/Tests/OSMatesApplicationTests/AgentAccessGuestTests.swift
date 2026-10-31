import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesApplication

// Programs in a machine are a client of their own, which only the person allows, on that machine and only for
// snapshots (ADR-0131).
@Suite(.timeLimit(.minutes(1))) struct AgentAccessGuestTests {
    let world = AgentWorld()

    var access: AgentAccess { world.access }

    func allow(_ machine: String = "dev", scopes: Set<AgentScope> = [.snapshots], for duration: GrantDuration = .always)
        async throws -> PermissionGrant
    {
        try await world.person.grant(
            GrantRequest(client: GuestClient.name, target: .machine(machine), scopes: scopes, duration: duration))
    }

    @Test func aGuestGrantIsItsMachinesAndSnapshotsOnly() async throws {
        let dev = try await world.machine()
        _ = try await world.machine("other")
        #expect(await access.guestAllowed(on: dev.id) == false, "off by default")

        let grant = try await allow()

        #expect(
            grant.clientKey == "guest:\(dev.id)" && grant.target == .machine(dev.id) && grant.scopes == [.snapshots])
        #expect(await access.guestAllowed(on: dev.id))
        let permissions = try await world.person.permissions()
        #expect(
            permissions.clients.contains { $0.client.key == grant.clientKey && $0.client.name == "Programs in dev" })
        await #expect(throws: ServiceError.self) { _ = try await allow(scopes: [.snapshots, .lifecycle]) }
        await #expect(throws: ServiceError.self) {
            _ = try await world.person.grant(
                GrantRequest(client: GuestClient.name, target: .newMachines, scopes: [.snapshots], duration: .always))
        }
        let other = try await world.supervisor.facts(of: "other")
        #expect(await access.guestAllowed(on: other.id) == false, "only its own machine")

        #expect(try await world.person.revoke(RevokeRequest(client: GuestClient.name, target: .machine("dev"))) == 1)
        #expect(await access.guestAllowed(on: dev.id) == false)
    }

    @Test func aGuestGrantIsRefusedOnATemporaryMachine() async throws {
        var dev = try await world.machine()
        dev.isEphemeral = true
        try await world.store.update(dev)
        await #expect(throws: ServiceError.invalidInput(GuestHostWords.notALibraryMachine)) { _ = try await allow() }
    }

    @Test func theNameGuestIsReserved() async throws {
        let dev = try await world.machine()
        let program = FakeCodeIdentity.team(
            "/usr/local/bin/guest", identifier: "guest", team: "AAAAAAAAAA", organization: "Example")
        world.identities.sign(file: program.executable, as: program)
        _ = try await world.person.grant(
            GrantRequest(client: program.executable, target: .machine("dev"), scopes: [.observe], duration: .day))

        let grant = try await allow()

        #expect(grant.clientKey.hasPrefix(AgentClient.guestKeyPrefix), "`guest` names the programs in the machine")
        let permissions = try await world.person.permissions()
        #expect(permissions.grants.filter { $0.target == .machine(dev.id) }.count == 2)
        #expect(try await world.person.revoke(RevokeRequest(client: GuestClient.name)) == 1, "every machine's")
        #expect(await access.guestAllowed(on: dev.id) == false)
    }

    @Test func aDeletedMachineTakesItsGuestGrant() async throws {
        let dev = try await world.machine()
        _ = try await allow()
        try await world.supervisor.deleteMachine(named: "dev")
        try await access.machineDeleted(dev.id)
        #expect(await access.guestAllowed(on: dev.id) == false)
    }
}

@Suite struct GuestClientKeyTests {
    @Test func neverMakesAGuestKey() {
        let forged = CodeSignature(
            executable: "/usr/local/bin/tool", identifier: "tool", teamIdentifier: "AAAAAAAAAA",
            designatedRequirement: "guest:6F1C0000-0000-0000-0000-000000000001", codeDirectoryHash: "ab12")
        let client = AgentClient(signature: forged)
        #expect(!client.key.hasPrefix(AgentClient.guestKeyPrefix))
        #expect(client.kind != .guest)
    }

    @Test func aGuestClientNamesItsMachine() throws {
        let machine = VirtualMachineID()
        let client = AgentClient.guest(of: machine, named: "dev")
        #expect(client.guestMachine == machine && client.displayName == "Programs in dev")
        #expect(client.kind.durations == [.day, .always])
        #expect(throws: AgentAccessError.self) {
            _ = try PermissionGrant.granting(
                [.snapshots], to: client, on: .machine(VirtualMachineID()), for: .always, at: .now)
        }
        #expect(throws: AgentAccessError.self) {
            _ = try PermissionGrant.granting([.execAdmin], to: client, on: .machine(machine), for: .always, at: .now)
        }
        #expect(throws: AgentAccessError.self) {
            _ = try PermissionGrant.granting([.snapshots], to: client, on: .machine(machine), for: .session, at: .now)
        }
        let grant = try PermissionGrant.granting([.snapshots], to: client, on: .machine(machine), for: .day, at: .now)
        #expect(grant.scopes == [.snapshots] && grant.expiresAt != nil)
    }
}
