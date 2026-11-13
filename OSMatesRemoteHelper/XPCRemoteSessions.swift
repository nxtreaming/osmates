import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesXPC
import Synchronization

// One XPC session to osmatesd's `.remote` service per agent session; its first message opens it (ADR-0150 point 8).
struct XPCRemoteSessionOpener: RemoteSessionOpener {
    let build: String
    // Ends an agent session for an older client's DELETE, its idle time or its token's expiry.
    let helper: any RemoteHelperService
    // Checks a cloud client's access token (ADR-0194).
    let cloud: any CloudClientHelperService

    func open(_ hello: RemoteAgentHello) async throws -> any RemoteSessionLink {
        let opened = OpenedSession()
        let connection = DaemonConnection.remoteAgentSession(
            build: build,
            {
                var again = hello
                again.resuming = opened.session?.id ?? hello.resuming
                return again
            },
            opened: { opened.session = $0 })
        try await connection.open()
        guard let session = opened.session else {
            throw ServiceError.remoteUnavailable("osmatesd opened no session")
        }
        return XPCRemoteSessionLink(
            session: session, service: XPCVirtualMachineService(connection: connection), connection: connection,
            helper: helper)
    }

    func check(_ token: RemoteTokenDigest) async throws {
        try await helper.checkRemoteToken(token)
    }

    func checkCloud(_ token: RemoteTokenDigest) async throws -> CloudAccess {
        try await cloud.checkCloudToken(token)
    }
}

final class XPCRemoteSessionLink: RemoteSessionLink {
    let session: RemoteAgentSession
    private let xpc: XPCVirtualMachineService
    private let connection: DaemonConnection
    private let helper: any RemoteHelperService

    init(
        session: RemoteAgentSession, service: XPCVirtualMachineService, connection: DaemonConnection,
        helper: any RemoteHelperService
    ) {
        self.session = session
        xpc = service
        self.connection = connection
        self.helper = helper
    }

    var service: any VirtualMachineService { xpc }
    var jobs: any JobService { xpc }
    var access: (any AgentAccessService)? { xpc }
    var edition: (any EditionSource)? { xpc }
    var policy: (any ManagedPolicySource)? { xpc }

    func end() async {
        try? await helper.endRemoteSession(session.id)
        await close()
    }

    func close() async {
        await connection.close()
    }
}

// The session osmatesd opened or gave back, which every new XPC session of the link asks for again.
private final class OpenedSession: Sendable {
    private let value = Mutex<RemoteAgentSession?>(nil)

    var session: RemoteAgentSession? {
        get { value.withLock { $0 } }
        set { value.withLock { $0 = newValue } }
    }
}
