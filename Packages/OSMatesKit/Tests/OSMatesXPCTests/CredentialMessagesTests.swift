import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain
import Testing

@testable import OSMatesXPC

// A credential's requests and replies cross XPC whole, and only an add or a change carries a value (ADR-0160).
@Suite struct CredentialMessagesTests {
    static let value = Data("ghp_4f2a9c0e1b7d".utf8)
    static let use = CredentialUse(
        host: CredentialHost(name: "api.github.com", port: 8443), place: .query(parameter: "access_token"))

    static func roundTrip(_ request: DaemonRequest) throws -> DaemonRequest {
        try MessageEnvelope.decode(DaemonRequest.self, from: MessageEnvelope.encode(request)).body
    }

    @Test func requestsRoundTrip() throws {
        let added = CredentialRequest(name: "gh", uses: [Self.use], variable: "GH_TOKEN")
        guard case .addCredential(let request, let value) = try Self.roundTrip(.addCredential(added, value: Self.value))
        else { throw Unexpected() }
        #expect(request == added && value == Self.value)
        let change = CredentialChange(variable: .remove, uses: [Self.use], value: true)
        guard
            case .changeCredential("gh", let decoded, let new) = try Self.roundTrip(
                .changeCredential(name: "gh", change, value: Self.value))
        else { throw Unexpected() }
        #expect(decoded == change && new == Self.value)
        let grant = CredentialGrantRequest(
            credential: "gh", machine: "dev", lifetime: .duration(seconds: 3600), includesClones: true)
        guard case .grantCredential(let granted) = try Self.roundTrip(.grantCredential(grant)) else {
            throw Unexpected()
        }
        #expect(granted == grant)
        guard case .revokeCredential("gh", .all) = try Self.roundTrip(.revokeCredential(name: "gh", from: .all)) else {
            throw Unexpected()
        }
        guard case .removeCredential("gh") = try Self.roundTrip(.removeCredential(name: "gh")) else {
            throw Unexpected()
        }
        guard
            case .trustCredentialAuthority("dev", true) = try Self.roundTrip(
                .trustCredentialAuthority(machine: "dev", remove: true))
        else { throw Unexpected() }
        #expect(
            DaemonRequest.trustCredentialAuthority(machine: "dev", remove: false).allowedCallers == [.app, .person])
    }

    // The guest's trust crosses as the agent said it, the person's request to the worker with the certificate alone.
    @Test func trustMessagesRoundTrip() throws {
        for state: GuestTrustState in [.trusted, .awaitingApproval, .removed, .unavailable(reason: "no tool")] {
            let reply = try MessageEnvelope.decode(
                DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.credentialTrust(state)))
            guard case .credentialTrust(let decoded) = reply.body else { throw Unexpected() }
            #expect(decoded == state)
            let worker = try MessageEnvelope.decode(
                WorkerReply.self, from: MessageEnvelope.encode(WorkerReply.trust(state)))
            guard case .trust(let fromWorker) = worker.body else { throw Unexpected() }
            #expect(fromWorker == state)
        }
        let install = GuestTrustRequest.install(authority: Data([0x30, 3]), approve: true)
        let request = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.setTrust(install)))
        guard case .setTrust(let decoded) = request.body else { throw Unexpected() }
        #expect(decoded == install)
    }

    @Test func repliesRoundTripWithoutAValue() throws {
        let definition = CredentialDefinition(name: "gh", uses: [Self.use])
        let grant = CredentialGrant(credential: definition.id, expiry: .machineStop, includesClones: true)
        let summary = CredentialSummary(
            definition,
            grants: [CredentialGrantSummary(machine: "dev", machineID: VirtualMachineID(), grant: grant, at: .now)])
        let encoded = try MessageEnvelope.encode(DaemonReply.credentials([summary]))
        guard case .credentials(let decoded) = try MessageEnvelope.decode(DaemonReply.self, from: encoded).body else {
            throw Unexpected()
        }
        #expect(decoded == [summary])
        let reply = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.credential(summary)))
        guard case .credential(let one) = reply.body else { throw Unexpected() }
        #expect(one == summary)
    }

    // The worker's side: its routes, which carry no value, its admissions, and the proxy's records.
    @Test func workerMessagesRoundTrip() throws {
        let machine = VirtualMachineID()
        let gateway = try #require(IPAddress("fd00::1"))
        guard
            case .credentialRoutes(gateway, 4242, machine) = try Self.roundTrip(
                .credentialRoutes(gateway: gateway, worker: 4242, machine: machine))
        else { throw Unexpected() }
        guard
            case .admitCredentialFlow(51_000, Self.use.host, 4242, machine) = try Self.roundTrip(
                .admitCredentialFlow(sourcePort: 51_000, host: Self.use.host, worker: 4242, machine: machine))
        else { throw Unexpected() }
        #expect(
            DaemonRequest.credentialRoutes(gateway: gateway, worker: 1, machine: machine).allowedCallers == [.worker])
        #expect(
            DaemonRequest.admitCredentialFlow(sourcePort: 1, host: Self.use.host, worker: 1, machine: machine)
                .allowedCallers == [.worker])
        let routes = CredentialRoutes(
            port: 49_200, hosts: [Self.use.host], authority: Data([0x30, 1]), revocationList: Data([0x30, 2]))
        let reply = try MessageEnvelope.decode(
            DaemonReply.self, from: MessageEnvelope.encode(DaemonReply.credentialRoutes(routes)))
        guard case .credentialRoutes(routes?) = reply.body else { throw Unexpected() }
        let set = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.setCredentialRoutes(routes)))
        guard case .setCredentialRoutes(routes?) = set.body else { throw Unexpected() }
        let record = EgressRecord.credential(
            host: Self.use.host, method: "GET", target: "/user?access_token=x", status: 200, credentials: ["gh"],
            decision: .allowed, reason: .credential, bytesOut: 1, bytesIn: 2, redactions: 1, misplaced: [],
            machine: machine)
        let noted = try MessageEnvelope.decode(
            WorkerRequest.self, from: MessageEnvelope.encode(WorkerRequest.noteEgress([record])))
        guard case .noteEgress([record]) = noted.body else { throw Unexpected() }
        #expect(record.target == "/user")
    }

    struct Unexpected: Error {}
}
