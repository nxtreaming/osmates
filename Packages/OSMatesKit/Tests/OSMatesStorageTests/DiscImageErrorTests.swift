import Foundation
import Testing

@testable import OSMatesStorage

// ADR-0104: only diskutil's word that it cannot mount or recognize a handed file makes it the wrong file.
@Suite(.timeLimit(.minutes(1))) struct DiscImageErrorTests {
    @Test func onlyAnImageDiskutilCannotMountIsTheWrongFile() {
        #expect(DiscImageError(reason: "", said: "Error: Failed to mount the volume\n").refusesImage)
        #expect(DiscImageError(reason: "", said: "Error: Disk Image has no mountable file system\n").refusesImage)
        #expect(DiscImageError(reason: "", said: "hdiutil: attach failed - image not recognized").refusesImage)
        #expect(!DiscImageError(reason: "The file doesn't exist.").refusesImage)
        #expect(!DiscImageError(reason: "", said: "Error: Resource temporarily unavailable").refusesImage)
    }

    // macOS 26's diskutil refuses a mount point that does not exist, and macOS 27's one it cannot make.
    @Test func aMountPointDiskutilCannotUseIsNotTheWrongFile() {
        let point = "/private/var/folders/T/osmates-mount-1"
        for said in [
            "Error: Mount point \(point) doesn't exist\n",
            "Error: Mount point \(point) doesn't exist and could not be created: Permission denied\n",
            "Error: Mount point \(point) should be a directory\n",
            "hdiutil: couldn't eject \"disk8\" - Resource busy\n",
        ] {
            #expect(!DiscImageError(reason: "", said: said).refusesImage, "\(said)")
        }
    }

    @Test func aToolThatDidNotRunSaidNothing() async {
        do {
            _ = try await Tool.run("/nonexistent/osmates-tool", [])
            Issue.record("the tool ran")
        } catch let error as DiscImageError {
            #expect(error.said == nil && !error.refusesImage)
        } catch {
            Issue.record("\(error)")
        }
    }

    @Test func aToolThatSaysWhyOnStandardOutputIsHeard() async {
        do {
            _ = try await Tool.run("/bin/sh", ["-c", "echo 'Error: Failed to mount the volume'; exit 1"])
            Issue.record("the tool succeeded")
        } catch let error as DiscImageError {
            #expect(error.refusesImage)
            #expect(error.reason == "sh exited with 1: Error: Failed to mount the volume\n")
        } catch {
            Issue.record("\(error)")
        }
    }
}
