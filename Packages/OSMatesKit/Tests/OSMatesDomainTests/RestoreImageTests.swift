import Foundation
import OSMatesDomain
import Testing

struct RestoreImageTests {
    // Virtualization's provisioning options make the account from macOS 27 on, on a Mac on macOS 27 or later
    // (ADR-0080, ADR-0221).
    @Test func providesAnAccountFromMacOS27() {
        func image(_ version: String) -> RestoreImage {
            RestoreImage(
                url: URL(filePath: "/tmp/restore.ipsw"), build: "26A434", version: version, minimumCPUCount: 2,
                minimumMemorySize: 4 << 30)
        }
        let macOS27 = HostMacOS(MacOSVersion(27))
        #expect(["27.0.1", "27", "28.0"].allSatisfy { image($0).providesAccount(on: macOS27) })
        #expect(!["26.6", "15.6.1", "", "x", ".27"].contains { image($0).providesAccount(on: macOS27) })
        #expect(!["27.0.1", "28.0"].contains { image($0).providesAccount(on: .floor) })
    }
}
