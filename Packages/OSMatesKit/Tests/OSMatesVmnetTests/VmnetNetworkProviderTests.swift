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

    // A network vmnet never makes stands for a slow create, which both requests share.
    @Test func requestsForOneNameShareItsCreate() async throws {
        let creates = Creates()
        let provider = VmnetNetworkProvider { try await creates.create($0) }
        let spec = NetworkSpec(name: "shared")
        async let first = Result { try await provider.acquire(spec) }
        async let second = Result { try await provider.acquire(spec) }
        while creates.waiting == 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
        #expect(await provider.networkNames().isEmpty)
        creates.release()
        let results = await [first, second]
        #expect(creates.count.withLock { $0 } == 1)
        for result in results {
            #expect(throws: NetworkSetupError.self) { try result.get() }
            if case .failure(let error as NetworkSetupError) = result {
                #expect(error.problem.step == .sharedNetwork)
                #expect(error.problem.cause == .noAnswer(afterMilliseconds: 8000))
            }
        }
    }
}
