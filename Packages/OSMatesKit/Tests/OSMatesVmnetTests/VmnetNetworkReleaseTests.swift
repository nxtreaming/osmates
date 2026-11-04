import Dispatch
import Foundation
import Synchronization
import Testing

@testable import OSMatesVmnet

// Objects in place of vmnet's networks, which unit tests cannot make: each release is counted, and their queue can be
// held.
final class StandInNetworks: Sendable {
    let queue = DispatchQueue(label: "com.osmates.tests.vmnet-release")
    private let ended = Mutex<[String]>([])

    private final class StandIn {
        let name: String
        let networks: StandInNetworks

        init(name: String, networks: StandInNetworks) {
            self.name = name
            self.networks = networks
        }

        deinit {
            networks.ended.withLock { $0.append(name) }
        }
    }

    func network(_ name: String) -> VmnetNetwork {
        let standIn = Unmanaged.passRetained(StandIn(name: name, networks: self)).toOpaque()
        return VmnetNetwork(retained: OpaquePointer(standIn), releasingOn: queue)
    }

    var released: [String] {
        ended.withLock { $0 }
    }

    // Bounded by the suite's time limit, not by a wait of its own.
    func untilReleased(_ names: [String]) async throws {
        while released != names {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    // Once every release queued so far has run.
    func settled() async {
        await withCheckedContinuation { continuation in queue.async { continuation.resume() } }
    }
}

// ADR-0148 decision 4: vmnet's release runs on the calls' queue wherever the last reference goes.
@Suite(.timeLimit(.minutes(1))) struct VmnetNetworkReleaseTests {
    @Test func theLastReferenceReleasesOnTheQueue() async throws {
        let networks = StandInNetworks()
        var holders = [networks.network("lab")]
        holders.append(holders[0])

        holders.removeFirst()
        #expect(networks.released.isEmpty)

        networks.queue.suspend()
        holders.removeAll()
        #expect(networks.released.isEmpty)
        networks.queue.resume()

        try await networks.untilReleased(["lab"])
    }
}
