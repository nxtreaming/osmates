import Darwin
import Foundation
import OSMatesDomain
import OSMatesSSH
import Synchronization
import Testing

// ssh-proxy dials first and goes through the guest agent when the dial cannot reach sshd, and says why (ADR-0084).
@Suite(.timeLimit(.minutes(1))) struct SSHProxyRouteTests {
    static let guest = IPv4Address(0xC0A8_4005)
    static let networks = (
        subnets: [IPv4Subnet(address: IPv4Address(0xC0A8_4000), prefixLength: 24)],
        addresses: [IPv4Address(0xC0A8_4001)]
    )

    final class Streams: Sendable {
        let opened = Mutex(0)
    }

    let streams = Streams()

    func endpoint(_ addresses: [IPv4Address] = [guest], system: GuestOperatingSystem = .linux) -> SSHEndpoint {
        SSHEndpoint(
            name: "dev", hostName: "dev", system: system, home: "/home/dat", addresses: addresses,
            configuration: URL(filePath: "/tmp/config"))
    }

    static func descriptor() -> Int32 {
        open("/dev/null", O_RDONLY)
    }

    func path(
        _ endpoint: SSHEndpoint, dialing dial: Result<Int32, SSHDialer.DialFailure>,
        stream: Result<Void, SSHProxyRoute.StreamFailure> = .success(())
    ) async throws(SSHProxyRoute.Failure) -> SSHProxyRoute.Path {
        let streams = streams
        return try await SSHProxyRoute.path(
            to: endpoint, port: 22, networks: Self.networks,
            dial: { _, _ throws(SSHDialer.DialFailure) in try dial.get() },
            openStream: { () throws(SSHProxyRoute.StreamFailure) in
                streams.opened.withLock { $0 += 1 }
                try stream.get()
                return FileHandle(fileDescriptor: Self.descriptor(), closeOnDealloc: true)
            })
    }

    func failure(
        _ endpoint: SSHEndpoint, dialing dial: Result<Int32, SSHDialer.DialFailure>,
        stream: SSHProxyRoute.StreamFailure
    ) async -> String? {
        do throws(SSHProxyRoute.Failure) {
            _ = try await path(endpoint, dialing: dial, stream: .failure(stream))
            return nil
        } catch {
            return error.message
        }
    }

    static let timedOut = SSHDialer.DialFailure.unreachable(
        .init(attempts: [.init(address: guest, outcome: .timedOut)]))
    static let refused = SSHDialer.DialFailure.unreachable(.init(attempts: [.init(address: guest, outcome: .refused)]))

    @Test func takesTheDialWhenItConnects() async throws {
        let socket = Self.descriptor()
        let path = try await path(endpoint(), dialing: .success(socket))
        #expect(path.connection.fileDescriptor == socket)
        #expect(path.note == nil)
        #expect(streams.opened.withLock { $0 } == 0, "no stream through the agent")
    }

    @Test(arguments: [
        ([IPv4Address](), "dev has no IPv4 address."),
        ([IPv4Address(0x0A00_0005)], "dev reports 10.0.0.5, none on a network of this Mac."),
    ])
    func goesThroughTheAgentWithoutAnAddressToDial(_ addresses: [IPv4Address], _ why: String) async throws {
        let path = try await path(endpoint(addresses), dialing: .failure(Self.timedOut))
        #expect(path.note == "reached dev through its guest agent: \(why)")
    }

    @Test func goesThroughTheAgentWhenTheDialFails() async throws {
        let refused = try await path(endpoint(), dialing: .failure(Self.refused))
        #expect(refused.note == "reached dev through its guest agent: dev refused ssh on port 22 at 192.168.64.5.")

        let silent = try await path(endpoint(system: .windows), dialing: .failure(Self.timedOut))
        let note = try #require(silent.note)
        #expect(
            note.hasPrefix("reached dev through its guest agent: ssh cannot reach dev on port 22 within 15 seconds"))
        #expect(note.contains("OpenSSH-Server-In-TCP"))
    }

    @Test func goesThroughTheAgentWhenMacOSDeniesTheLocalNetwork() async throws {
        let path = try await path(endpoint(), dialing: .failure(.localNetworkDenied))
        #expect(
            path.note
                == "reached dev through its guest agent: macOS does not let the app that runs ssh reach the local "
                + "network.")
    }

    @Test func aRefusalThroughTheAgentKeepsSSHsRefusal() async {
        #expect(
            await failure(endpoint(), dialing: .failure(Self.timedOut), stream: .refused)
                == "dev refused ssh on port 22: sshd does not run in the guest.")
    }

    @Test func namesBothPathsWhenNeitherReachesTheGuest() async {
        #expect(
            await failure(endpoint(), dialing: .failure(.localNetworkDenied), stream: .failed("the agent is busy"))
                == "macOS does not let the app that runs ssh reach the local network. Through the guest agent: the "
                + "agent is busy")
        #expect(
            await failure(endpoint(), dialing: .failure(Self.refused), stream: .failed("the agent is busy"))
                == "dev refused ssh on port 22: sshd does not run in the guest. Through the guest agent: the agent is "
                + "busy")
    }
}
