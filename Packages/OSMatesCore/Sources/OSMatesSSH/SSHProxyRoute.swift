import Foundation
import OSMatesDomain

// ssh-proxy's path to a guest: the dial, and the guest agent's stream when the dial cannot reach sshd (ADR-0084).
public enum SSHProxyRoute {
    public enum StreamFailure: Error, Hashable, Sendable {
        // Nothing listens on the port in the guest, as the agent found.
        case refused
        case failed(String)
    }

    // The connection for ssh, and the line ssh-proxy prints on standard error first.
    public struct Path: Sendable {
        public var connection: FileHandle
        public var note: String?
    }

    // Neither path reached sshd; the line ssh-proxy prints before it fails.
    public struct Failure: Error, Hashable, Sendable {
        public var message: String
    }

    public typealias Dial = @Sendable ([IPv4Address], UInt16) async throws(SSHDialer.DialFailure) -> Int32
    public typealias OpenStream = @Sendable () async throws(StreamFailure) -> FileHandle

    public static func path(
        to endpoint: SSHEndpoint, port: UInt16, networks: (subnets: [IPv4Subnet], addresses: [IPv4Address]),
        dial: Dial, openStream: OpenStream
    ) async throws(Failure) -> Path {
        let candidates = SSHRoute.candidates(
            endpoint.addresses, subnets: networks.subnets, macAddresses: networks.addresses)
        // Why the dial did not reach the guest, and whether sshd refused it.
        let direct: String
        var refused = false
        if candidates.isEmpty {
            let addresses = endpoint.addresses.map(\.description).formatted(.list(type: .and))
            direct =
                endpoint.addresses.isEmpty
                ? "\(endpoint.name) has no IPv4 address."
                : "\(endpoint.name) reports \(addresses), none on a network of this Mac."
        } else {
            do throws(SSHDialer.DialFailure) {
                let socket = try await dial(candidates, port)
                return Path(connection: FileHandle(fileDescriptor: socket, closeOnDealloc: true))
            } catch {
                switch error {
                case .unreachable(let failure) where failure.isRefusal:
                    let tried = failure.attempts.map(\.address.description).formatted(.list(type: .and))
                    direct = "\(endpoint.name) refused ssh on port \(port) at \(tried)."
                    refused = true
                case .unreachable(let failure):
                    direct = failure.reason(reaching: endpoint, port: port)
                case .localNetworkDenied:
                    direct = "macOS does not let the app that runs ssh reach the local network."
                }
            }
        }
        let stream: FileHandle
        do throws(StreamFailure) {
            stream = try await openStream()
        } catch {
            switch error {
            case .refused:
                throw Failure(message: SSHDialer.refusal(by: endpoint, port: port))
            case .failed(let reason):
                let why = refused ? SSHDialer.refusal(by: endpoint, port: port) : direct
                throw Failure(message: "\(why) Through the guest agent: \(reason)")
            }
        }
        return Path(connection: stream, note: "reached \(endpoint.name) through its guest agent: \(direct)")
    }
}
