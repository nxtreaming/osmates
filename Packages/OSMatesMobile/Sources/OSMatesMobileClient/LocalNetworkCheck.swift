import Foundation
import Network
import OSMatesMobileDomain
import dnssd

// URLSession doesn't say that the person turned Local Network off. A connection that waits does.
public struct LocalNetworkCheck: Sendable {
    public static let timeout = Duration.seconds(2)

    public init() {}

    // One is enough: the setting is for the whole app.
    func isDenied(for addresses: [MacAddress]) async -> Bool {
        // A Watch has no such setting, and its system fails every connection of this framework (TN3135).
        #if os(watchOS)
            return false
        #else
            return await withDenials(for: addresses)
        #endif
    }

    private func withDenials(for addresses: [MacAddress]) async -> Bool {
        await withTaskGroup(of: Bool.self) { group in
            for address in addresses { group.addTask { await isDenied(for: address) } }
            defer { group.cancelAll() }
            return await group.contains(true)
        }
    }

    // An IP address has it in its path. A `.local` name isn't looked up, and its path says nothing.
    public static func isDenial(_ error: NWError, _ reason: NWPath.UnsatisfiedReason?) -> Bool {
        if case .dns(let code) = error, code == DNSServiceErrorType(kDNSServiceErr_PolicyDenied) { return true }
        return reason == .localNetworkDenied
    }

    private func isDenied(for address: MacAddress) async -> Bool {
        guard let port = UInt16(exactly: address.port).flatMap(NWEndpoint.Port.init(rawValue:)) else { return false }
        let connection = NWConnection(host: NWEndpoint.Host(address.host), port: port, using: .tcp)
        let (states, state) = AsyncStream.makeStream(of: NWConnection.State.self)
        connection.stateUpdateHandler = { state.yield($0) }
        connection.start(queue: .global(qos: .userInitiated))
        defer { connection.cancel() }
        return await withTaskGroup(of: Bool.self) { group in
            group.addTask {
                for await state in states {
                    switch state {
                    case .waiting(let error): return Self.isDenial(error, connection.currentPath?.unsatisfiedReason)
                    case .ready, .failed, .cancelled: return false
                    default: continue
                    }
                }
                return false
            }
            group.addTask {
                try? await Task.sleep(for: Self.timeout)
                return false
            }
            defer { group.cancelAll() }
            return await group.next() ?? false
        }
    }
}
