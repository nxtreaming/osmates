import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Synchronization
import Testing

// ADR-0150 point 9.
extension VirtualMachineSupervisorTests {
    @Test func keepsARemoteHoldersLeaseUntilRemoteEndsIt() async throws {
        _ = try await libraryMachine(makeSupervisor())
        let clone = try await ownedClone("held", owner: Self.goneOwner, isEphemeral: false)
        let session = AgentSessionID.remote(RemoteSessionID())
        let lease = MachineLease(
            machine: clone.id,
            holder: LeaseHolder(session: session, clientKey: "remote:tok-0123456789ab", name: "ci", displayName: "ci"),
            acquiredAt: .now)
        let found = Locked<[(RemoteSessionID, String)]>([])
        let successor = makeSupervisor()
        let assignment = try await rejoin(clone, in: successor, control: lease)
        #expect(assignment.control?.holder.session == session)
        await successor.keepRemoteSessions { id, key in found.withLock { $0.append((id, key)) } }
        #expect(found.withLock { $0.map(\.0) } == [session.remote].compactMap { $0 })
        #expect(found.withLock { $0.map(\.1) } == ["remote:tok-0123456789ab"])

        await successor.agentSessionEnded(session)
        #expect(try await successor.info(of: "held").control == nil)
    }
}
