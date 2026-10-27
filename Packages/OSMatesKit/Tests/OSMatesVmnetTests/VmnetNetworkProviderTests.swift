import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesVmnet

@Suite(.timeLimit(.minutes(1))) struct VmnetNetworkProviderTests {
    final class Creates: Sendable {
        let count = Mutex(0)
        let gate = Mutex<[CheckedContinuation<Void, Never>]>([])

        func create(_ spec: NetworkSpec) async throws -> VmnetNetwork {
            count.withLock { $0 += 1 }
            await withCheckedContinuation { continuation in gate.withLock { $0.append(continuation) } }
            throw VmnetError.noAnswer(.createNetwork, after: .seconds(8))
        }

        func release() {
            let waiting = gate.withLock { gate in
                defer { gate = [] }
                return gate
            }
            for continuation in waiting {
                continuation.resume()
            }
        }

        var waiting: Int { gate.withLock { $0.count } }
    }

    // Bounded by the suite's time limit, not by a wait of its own.
    func until(_ condition: () -> Bool) async throws {
        while !condition() {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    static func expectNoAnswer(_ result: Result<NetworkLease, any Error>) {
        #expect(throws: NetworkSetupError.self) { try result.get() }
        if case .failure(let error as NetworkSetupError) = result {
            #expect(error.problem.step == .sharedNetwork)
            #expect(error.problem.cause == .noAnswer(afterMilliseconds: 8000))
        }
    }

    // A network vmnet never makes stands for a slow create, which both requests share. The create is let go only once
    // both wait for it.
    @Test func requestsForOneNameShareItsCreate() async throws {
        let creates = Creates()
        let provider = VmnetNetworkProvider { try await creates.create($0) }
        let spec = NetworkSpec(name: "shared")
        async let first = Result { try await provider.acquire(spec) }
        async let second = Result { try await provider.acquire(spec) }
        try await until { provider.requests(waitingFor: "shared") == 2 && creates.waiting == 1 }
        #expect(await provider.networks().isEmpty)
        creates.release()
        let results = await [first, second]
        #expect(creates.count.withLock { $0 } == 1)
        for result in results {
            Self.expectNoAnswer(result)
        }
        #expect(provider.requests(waitingFor: "shared") == 0)
    }

    // The order that hung under load: a request that comes once the shared create has failed makes its own, which
    // vmnet answers or not on its own.
    @Test func aRequestAfterAFailedCreateMakesItsOwn() async throws {
        let creates = Creates()
        let provider = VmnetNetworkProvider { try await creates.create($0) }
        let spec = NetworkSpec(name: "shared")
        let first = Task { await Result { try await provider.acquire(spec) } }
        try await until { creates.waiting == 1 }
        creates.release()
        Self.expectNoAnswer(await first.value)
        #expect(provider.requests(waitingFor: "shared") == 0)

        let second = Task { await Result { try await provider.acquire(spec) } }
        try await until { creates.waiting == 1 }
        #expect(provider.requests(waitingFor: "shared") == 1)
        creates.release()

        Self.expectNoAnswer(await second.value)
        #expect(creates.count.withLock { $0 } == 2)
    }
}
