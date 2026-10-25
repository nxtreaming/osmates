import Foundation
import OSMatesDomain
import Testing

struct RestoreImageTests {
    // Virtualization's provisioning options make the account from macOS 27 on (ADR-0080).
    @Test func providesAnAccountFromMacOS27() {
        func image(_ version: String) -> RestoreImage {
            RestoreImage(
                url: URL(filePath: "/tmp/restore.ipsw"), build: "26A434", version: version, minimumCPUCount: 2,
                minimumMemorySize: 4 << 30)
        }
        #expect(["27.0.1", "27", "28.0"].allSatisfy { image($0).providesAccount })
        #expect(!["26.6", "15.6.1", "", "x", ".27"].contains { image($0).providesAccount })
    }
}
