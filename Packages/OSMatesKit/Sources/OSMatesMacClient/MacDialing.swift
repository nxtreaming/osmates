import Darwin
import Foundation
import Network
import OSMatesApplication
import OSMatesDomain
import OSMatesMobileClient
import OSMatesMobileDevice
import OSMatesMobileDomain
import os

// osmatesd's dials to Macs over their remote API. What is wrong with a connection is said on its socket, where the app
// has the words for it.
public struct MacDialing: Sendable {
    public typealias Answer = @Sendable (RemoteDialID, RemoteDialOutcome, FileHandle?) async throws -> Void

    private let relay: MacRelay
    private let name: String
    private let answer: Answer
    private let lines: RelayLines
    private let screen: @Sendable (FileHandle) -> any ViewChannel

    public init(
        relay: MacRelay, name: String, lines: @escaping RelayLines,
        screen: @escaping @Sendable (FileHandle) -> any ViewChannel, answer: @escaping Answer
    ) {
        self.relay = relay
        self.name = name
        self.answer = answer
        self.lines = lines
        self.screen = screen
    }

    // `answering` runs before the answer goes to osmatesd, whose state then drops the dial. A cancel closes the app's
    // socket, which ends what goes over it.
    public func dial(_ dial: RemoteDial, answering: @escaping @Sendable () async -> Void = {}) async {
        if case .arrival(let mac, let ask) = dial.to {
            let outcome: RemoteDialOutcome
            do throws(MacFailure) {
                outcome = .answered(try await relay.ask(ask, of: OSMatesMobileDomain.PairedMac(mac)))
            } catch {
                outcome = .failed(error.reason(mac.name))
            }
            await answering()
            try? await answer(dial.id, outcome, nil)
            return
        }
        guard let (local, handed) = Self.pair() else {
            try? await answer(dial.id, .failed("no socket pair"), nil)
            return
        }
        await answering()
        do { try await answer(dial.id, .connected, handed) } catch { return }
        try? handed.close()
        switch dial.to {
        case .pair(let text, let keys, let model):
            let app = lines(local, MacRelay.longestCall)
            await withTaskCancellationHandler {
                let address: MacAddress
                do throws(MacFailure) { address = try await Self.address(text) } catch {
                    return await relay.refuse(app, error)
                }
                await relay.pair(
                    at: address, as: DeviceDescription(name: name, kind: .mac, model: model), showing: keys, over: app)
            } onCancel: {
                app.close()
            }
        case .requests(let mac):
            let app = lines(local, MacRelay.longestCall)
            await withTaskCancellationHandler {
                await relay.serve(OSMatesMobileDomain.PairedMac(mac), over: app)
            } onCancel: {
                app.close()
            }
        case .screen(let mac, let path):
            let app = screen(local)
            await withTaskCancellationHandler {
                await relay.serveScreen(OSMatesMobileDomain.PairedMac(mac), at: path, over: app)
            } onCancel: {
                app.close()
            }
        case .agent(let mac, let hello):
            let program = lines(local, AgentLines.longest)
            await withTaskCancellationHandler {
                await relay.serveAgent(hello, on: OSMatesMobileDomain.PairedMac(mac), over: program)
            } onCancel: {
                program.close()
            }
        case .arrival: break
        }
    }

    // AF_UNIX stream sockets, each closed with its FileHandle and not passed to a child.
    static func pair() -> (FileHandle, FileHandle)? {
        var descriptors: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &descriptors) == 0 else { return nil }
        for descriptor in descriptors {
            _ = fcntl(descriptor, F_SETFD, FD_CLOEXEC)
            // Before the other end can close, after which macOS refuses the option and a write would end the program.
            var on: Int32 = 1
            setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        }
        return (
            FileHandle(fileDescriptor: descriptors[0], closeOnDealloc: true),
            FileHandle(fileDescriptor: descriptors[1], closeOnDealloc: true)
        )
    }

    // A Mac as Bonjour announces it is found first.
    static func address(_ text: String) async throws(MacFailure) -> MacAddress {
        switch try? DeviceAddress(text) {
        case .host(let host, let port): MacAddress(host: host, port: Int(port))
        case .service(let name): try await BonjourAddress.find(name)
        case nil: throw .unreachable
        }
    }
}

extension MacRelay {
    func refuse(_ app: any LineChannel, _ failure: MacFailure) async {
        await app.send(RelayLine.encode(PairingRelay.failed(.mac(failure))))
        app.close()
    }
}

extension MacFailure {
    public func reason(_ mac: String) -> FailureReason { .remote(.otherMac(other, name: mac)) }

    fileprivate var other: OtherMacFailure {
        switch self {
        case .noNetwork: .noNetwork
        case .unreachable: .unreachable
        case .localNetworkDenied: .localNetworkDenied
        case .otherComputer: .otherComputer
        case .endedAfterKey: .endedConnection
        case .maybeRemoved, .removed: .notKnownThere
        case .appTooOld: .tooNew
        case .macTooOld: .tooOld
        case .cannotConfirm: .cannotConfirm
        case .keys: .keysNotWorking
        case .refused(let problem):
            .refused([problem.title, problem.detail].compactMap(\.self).joined(separator: " "))
        }
    }
}

extension PairingFailure {
    // Why, for the person at this Mac.
    public func reason(_ mac: String) -> FailureReason { .remote(.otherMac(other, name: mac)) }

    private var other: OtherMacFailure {
        switch self {
        case .refused: .pairingRefused
        case .expired: .pairingExpired
        case .closed: .pairingClosed
        case .busy: .pairingBusy
        case .otherDigits: .otherDigits
        case .notSaved: .pairingNotSaved
        case .notAnAddress: .notAnAddress
        case .notAPairingCode, .codeOutOfDate: .codeOutOfDate
        case .mac(let failure): failure.other
        }
    }
}

// Where a Mac that Bonjour announces answers now: Network.framework connects to the service and says to what.
enum BonjourAddress {
    static let limit = DispatchTimeInterval.seconds(8)

    static func find(_ name: String) async throws(MacFailure) -> MacAddress {
        let tcp = NWParameters.tcp
        // A link-local IPv6 address needs its interface, which a URL can't carry.
        (tcp.defaultProtocolStack.internetProtocol as? NWProtocolIP.Options)?.version = .v4
        let connection = NWConnection(
            to: .service(name: name, type: NetworkListener.serviceType, domain: "local.", interface: nil), using: tcp)
        let queue = DispatchQueue(label: "com.osmates.bonjour-address")
        defer { connection.cancel() }
        let states = AsyncStream<NWConnection.State> { continuation in
            connection.stateUpdateHandler = { continuation.yield($0) }
            queue.asyncAfter(deadline: .now() + limit) { continuation.finish() }
            connection.start(queue: queue)
        }
        return try await address(
            in: states, reason: { connection.currentPath?.unsatisfiedReason },
            endpoint: { connection.currentPath?.remoteEndpoint })
    }

    // macOS denies the network until the person answers its question, so a denial counts once the states end.
    static func address(
        in states: AsyncStream<NWConnection.State>, reason: () -> NWPath.UnsatisfiedReason?,
        endpoint: () -> NWEndpoint?
    ) async throws(MacFailure) -> MacAddress {
        var isDenied = false
        for await state in states {
            switch state {
            case .ready:
                guard case .hostPort(.ipv4(let host), let port)? = endpoint() else { throw .unreachable }
                let octets = host.rawValue.map(String.init).joined(separator: ".")
                return MacAddress(host: octets, port: Int(port.rawValue), kind: .localNetwork)
            case .waiting(let error): isDenied = LocalNetworkCheck.isDenial(error, reason())
            case .failed, .cancelled: throw .unreachable
            default: continue
            }
        }
        throw isDenied ? .localNetworkDenied : .unreachable
    }
}
