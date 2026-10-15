import Darwin
import Foundation
import OSMatesDomain
import OSMatesSSH
import Synchronization
import Testing

// The dialer connects for ssh and hands it the socket as OpenSSH's ProxyUseFdpass takes it (ADR-0056).
@Suite(.timeLimit(.minutes(1))) struct SSHDialerTests {
    let loopback = IPv4Address(0x7F00_0001)

    // A socket listening on the loopback, and its port.
    func listener() throws -> (descriptor: Int32, port: UInt16) {
        let descriptor = socket(AF_INET, SOCK_STREAM, 0)
        try #require(descriptor >= 0)
        var address = sockaddr_in()
        address.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        address.sin_family = sa_family_t(AF_INET)
        address.sin_addr.s_addr = loopback.value.bigEndian
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let bound = withUnsafeMutablePointer(to: &address) { pointer in
            pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { address in
                bind(descriptor, address, length) == 0 && listen(descriptor, 1) == 0
                    && getsockname(descriptor, address, &length) == 0
            }
        }
        try #require(bound)
        return (descriptor, UInt16(bigEndian: address.sin_port))
    }

    // The descriptor in an SCM_RIGHTS message, as OpenSSH's mm_receive_fd reads it.
    func receive(over socket: Int32) -> Int32? {
        var byte: UInt8 = 1
        var control = [UInt8](repeating: 0, count: 64)
        return control.withUnsafeMutableBytes { control in
            withUnsafeMutableBytes(of: &byte) { byte in
                var vector = iovec(iov_base: byte.baseAddress, iov_len: 1)
                return withUnsafeMutablePointer(to: &vector) { vector in
                    var message = msghdr(
                        msg_name: nil, msg_namelen: 0, msg_iov: vector, msg_iovlen: 1,
                        msg_control: control.baseAddress, msg_controllen: socklen_t(control.count), msg_flags: 0)
                    guard recvmsg(socket, &message, 0) == 1, let base = control.baseAddress else { return nil }
                    let header = base.load(as: cmsghdr.self)
                    guard header.cmsg_level == SOL_SOCKET, header.cmsg_type == SCM_RIGHTS else { return nil }
                    let offset = (MemoryLayout<cmsghdr>.size + 3) & ~3
                    return (base + offset).loadUnaligned(as: Int32.self)
                }
            }
        }
    }

    @Test func connectsAndHandsTheSocketOver() throws {
        let server = try listener()
        defer { close(server.descriptor) }
        let connected = try SSHDialer().connect(to: [loopback], port: server.port, budget: .seconds(5))
        let accepted = accept(server.descriptor, nil, nil)
        defer { close(accepted) }
        var pair: [Int32] = [0, 0]
        try #require(socketpair(AF_UNIX, SOCK_STREAM, 0, &pair) == 0)
        defer {
            for end in pair { close(end) }
        }

        try SSHDialer.send(connected, over: pair[0])
        close(connected)
        let received = try #require(receive(over: pair[1]))
        defer { close(received) }

        let greeting = Array("SSH-2.0-test\r\n".utf8)
        #expect(write(received, greeting, greeting.count) == greeting.count)
        var read = [UInt8](repeating: 0, count: greeting.count)
        #expect(Darwin.read(accepted, &read, read.count) == greeting.count)
        #expect(read == greeting)
    }

    @Test func aClosedPortRefusesAtOnce() throws {
        let server = try listener()
        close(server.descriptor)
        let started = ContinuousClock.now

        #expect(throws: SSHDialer.Failure(attempts: [.init(address: loopback, outcome: .refused)])) {
            _ = try SSHDialer().connect(to: [loopback], port: server.port, budget: .seconds(5))
        }
        #expect(ContinuousClock.now - started < .seconds(1))
    }

    @Test func triesFourAddressesWithinTheBudget() throws {
        let tried = Mutex<[(IPv4Address, Duration)]>([])
        let dialer = SSHDialer { address, _, timeout in
            tried.withLock { $0.append((address, timeout)) }
            Thread.sleep(forTimeInterval: timeout / .seconds(1))
            return .failure(.timedOut)
        }
        let candidates = (2...6).map { IPv4Address(0xC0A8_4000 + UInt32($0)) }
        let started = ContinuousClock.now

        #expect(throws: SSHDialer.Failure.self) {
            _ = try dialer.connect(to: candidates, port: 22, budget: .milliseconds(400))
        }

        let attempts = tried.withLock { $0 }
        #expect(attempts.map(\.0) == Array(candidates.prefix(4)))
        #expect(ContinuousClock.now - started < .milliseconds(700))
        #expect(attempts.allSatisfy { $0.1 <= .milliseconds(400) })
    }

    final class Connects: Sendable {
        let count = Mutex(0)

        var value: Int { count.withLock { $0 } }
    }

    // A dialer whose connects fail `failures` times and then give descriptor 42, and whose Local Network check says
    // `denied`.
    func dialer(failures: Int, denied: Bool) -> (SSHDialer, Connects) {
        let connects = Connects()
        let dialer = SSHDialer(
            connect: { _, _, _ in
                connects.count.withLock { count in
                    count += 1
                    return count > failures ? .success(42) : .failure(.unreachable("No route to host"))
                }
            },
            localNetworkDenied: { _, _ in denied })
        return (dialer, connects)
    }

    let quickWait = SSHDialer.LocalNetworkWait(duration: .milliseconds(300), interval: .milliseconds(50))

    @Test func givesUpWhenTheLocalNetworkStaysDenied() async {
        let (dialer, connects) = dialer(failures: .max, denied: true)
        var notices = 0
        let started = ContinuousClock.now

        do throws(SSHDialer.DialFailure) {
            _ = try await dialer.dial([loopback], port: 22, waiting: quickWait) { notices += 1 }
            Issue.record("The dialer connected.")
        } catch {
            #expect(error == .localNetworkDenied)
        }

        let elapsed = ContinuousClock.now - started
        #expect(notices == 1)
        #expect(connects.value >= 3)
        #expect(elapsed >= .milliseconds(300) && elapsed < .seconds(2))
    }

    @Test func connectsOnceTheLocalNetworkIsAllowed() async throws {
        let (dialer, connects) = dialer(failures: 2, denied: true)
        var notices = 0

        let descriptor = try await dialer.dial([loopback], port: 22, waiting: quickWait) { notices += 1 }

        #expect(descriptor == 42)
        #expect(notices == 1)
        #expect(connects.value == 3)
    }

    @Test func reportsTheAttemptsAtOnceWhenTheLocalNetworkIsNotDenied() async {
        let (dialer, connects) = dialer(failures: .max, denied: false)
        var notices = 0

        do throws(SSHDialer.DialFailure) {
            _ = try await dialer.dial([loopback], port: 22, waiting: quickWait) { notices += 1 }
            Issue.record("The dialer connected.")
        } catch {
            let attempt = SSHDialer.Attempt(address: loopback, outcome: .unreachable("No route to host"))
            #expect(error == .unreachable(SSHDialer.Failure(attempts: [attempt])))
        }

        #expect(notices == 0)
        #expect(connects.value == 1)
    }

    func endpoint(_ system: GuestOperatingSystem) -> SSHEndpoint {
        SSHEndpoint(
            name: "wssh", hostName: "wssh", system: system, home: "/C:/Users/dat",
            addresses: [IPv4Address(0xC0A8_4006)], configuration: URL(filePath: "/tmp/config"))
    }

    @Test func aWindowsGuestThatDoesNotAnswerNamesItsFirewallRule() {
        let failure = SSHDialer.Failure(attempts: [.init(address: IPv4Address(0xC0A8_4006), outcome: .timedOut)])

        let windows = failure.reason(reaching: endpoint(.windows), port: 22)
        #expect(windows.hasPrefix("ssh cannot reach wssh on port 22 within 15 seconds: 192.168.64.6 did not answer."))
        #expect(windows.contains("OpenSSH-Server-In-TCP covers private networks only"))
        #expect(
            windows.contains(
                "osmates vm exec wssh -- powershell -NoProfile -Command \"Set-NetFirewallRule -Name "
                    + "OpenSSH-Server-In-TCP -Profile Any\""))

        let linux = failure.reason(reaching: endpoint(.linux), port: 22)
        #expect(!linux.contains("OpenSSH-Server-In-TCP"))
        #expect(linux.hasSuffix("A VPN or a firewall, on the Mac or in the guest, may block it."))
    }

    @Test func aRefusalSaysWhichServerDoesNotRun() {
        let failure = SSHDialer.Failure(attempts: [.init(address: IPv4Address(0xC0A8_4006), outcome: .refused)])

        #expect(
            failure.reason(reaching: endpoint(.windows), port: 22)
                == "wssh refused ssh on port 22: OpenSSH Server does not run in the guest.")
        let unreachable = SSHDialer.Failure(attempts: [
            .init(address: IPv4Address(0xC0A8_4006), outcome: .unreachable("No route to host"))
        ])
        #expect(!unreachable.reason(reaching: endpoint(.windows), port: 22).contains("OpenSSH-Server-In-TCP"))
    }

    @Test func listsTheMacsNetworksWithoutLoopback() {
        let (subnets, addresses) = SSHDialer.macNetworks()
        #expect(!addresses.contains(loopback))
        for subnet in subnets {
            #expect(!subnet.contains(loopback))
            #expect((1...32).contains(subnet.prefixLength))
            #expect(subnet.address.value & ~subnet.mask.value == 0, "\(subnet) is a network's address")
        }
        #expect(addresses.allSatisfy { address in subnets.contains { $0.contains(address) } })
    }
}
