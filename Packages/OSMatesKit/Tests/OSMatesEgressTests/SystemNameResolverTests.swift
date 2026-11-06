import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesEgress

// A locally served name belongs to the network, so the Mac's resolver is never asked for one (TN3179, RFC 6762 3).
@Suite(.timeLimit(.minutes(1)))
struct SystemNameResolverTests {
    @Test(arguments: ["localhost", "db.localhost", "printer.local", "1.0.254.169.in-addr.arpa"])
    func aLocallyServedNameAnswersNoSuchRecordWithoutAQuery(_ text: String) async throws {
        let name = try DomainName(text)
        #expect(name.isLocallyServed)
        let answers = Mutex<[NameResolution]>([])

        SystemNameResolver().resolve(.name(name), type: 1) { resolution in answers.withLock { $0.append(resolution) } }

        // A query answers later, on the resolver's queue; the guard answers before resolve returns.
        #expect(answers.withLock { $0 } == [.noSuchRecord])
        try await Task.sleep(for: .milliseconds(200))
        #expect(answers.withLock { $0 } == [.noSuchRecord], "the answer runs once")
    }
}
