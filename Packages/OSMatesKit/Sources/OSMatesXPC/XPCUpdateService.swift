import Foundation
import OSMatesApplication
import OSMatesContracts
import OSMatesDomain

// osmatesd's side of an update, through the bootstrap any build reads; the bring back only from a client of osmatesd's
// build (ADR-0093).
public struct XPCUpdateService: UpdateService {
    private let connection: DaemonConnection

    public init(connection: DaemonConnection) {
        self.connection = connection
    }

    public func identity() async throws -> ServiceIdentity {
        let build = connection.build
        return try await connection.sendBootstrap(
            { XPCDictionaryBox(dictionary: BootstrapMessages.message(.identity, build: build)) },
            BootstrapMessages.identityReply)
    }

    public func plan() async throws -> UpdatePlan {
        let build = connection.build
        return try await connection.sendBootstrap(
            {
                XPCDictionaryBox(dictionary: BootstrapMessages.message(.plan, build: build))
            }, Self.plan)
    }

    public func drain(_ choices: [String: UpdateChoice], application: String, unattended: Bool) async throws
        -> UpdatePlan
    {
        let build = connection.build
        return try await connection.sendBootstrap(
            {
                XPCDictionaryBox(
                    dictionary: BootstrapMessages.drain(
                        choices, application: application, unattended: unattended, build: build))
            }, Self.plan)
    }

    private static func plan(_ reply: XPCDictionary) throws -> UpdatePlan {
        guard let plan = BootstrapMessages.plan(from: reply) else { throw BootstrapMessages.failure(of: reply) }
        return plan
    }

    public func bringBackStatus() async throws -> [BringBack] {
        guard case .bringBack(let machines) = try await connection.send(.bringBackStatus).reply else {
            throw XPCTransportError.unexpectedReply("bringBackStatus")
        }
        return machines
    }
}
