import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0199: a spec file names no security key, which could be another machine's sealed file.
extension VirtualMachineSupervisorTests {
    @Test func refusesASpecFileWithASecurityKey() async throws {
        let supervisor = makeSupervisor()
        var spec = Fixtures.spec(name: "win")
        spec.boot = .firmware(
            FirmwareBoot(
                code: URL(filePath: "/firmware/code.fd"), variables: URL(filePath: "/machine/nvram.bin"),
                processor: .standard))
        spec.guestSystem = .windows
        spec.securityKey = URL(filePath: "/Users/dat/OSMates/other.osmates/security-key.json")
        #expect(spec.takesSecurityKey)

        await #expect(throws: ServiceError.self) { _ = try await supervisor.start(spec) }
        #expect(launcher.launched.isEmpty)
    }
}
