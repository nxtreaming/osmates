import Foundation
import OSMatesDomain
import OSMatesProcess
import Testing

@testable import OSMatesStorage

// ADR-0104: only diskutil's word that it cannot mount or recognize a handed file makes it the wrong file; any other
// failure of a tool stays the tool's, with its command, how it ended and what it said (ADR-0244).
@Suite(.timeLimit(.minutes(1))) struct SystemToolTests {
    static func exited(saying said: String) -> ToolFailure {
        ToolFailure(command: "/usr/sbin/diskutil image attach", end: .exited(1), said: said)
    }

    @Test func onlyAnImageDiskutilCannotMountIsTheWrongFile() {
        #expect(MountedImage.refuses(Self.exited(saying: "Error: Failed to mount the volume")))
        #expect(MountedImage.refuses(Self.exited(saying: "Error: Disk Image has no mountable file system")))
        #expect(MountedImage.refuses(Self.exited(saying: "hdiutil: attach failed - image not recognized")))
        #expect(!MountedImage.refuses(Self.exited(saying: "Error: Resource temporarily unavailable")))
        #expect(
            !MountedImage.refuses(
                ToolFailure(command: "/usr/sbin/diskutil", end: .notStarted("The file doesn't exist."))))
        #expect(
            !MountedImage.refuses(
                ToolFailure(command: "/usr/sbin/diskutil", end: .signalled(9), said: "failed to mount")))
    }

    // macOS 26's diskutil refuses a mount point that does not exist, and macOS 27's one it cannot make.
    @Test func aMountPointDiskutilCannotUseIsNotTheWrongFile() {
        let point = "/private/var/folders/T/osmates-mount-1"
        for said in [
            "Error: Mount point \(point) doesn't exist",
            "Error: Mount point \(point) doesn't exist and could not be created: Permission denied",
            "Error: Mount point \(point) should be a directory",
            "hdiutil: couldn't eject \"disk8\" - Resource busy",
        ] {
            #expect(!MountedImage.refuses(Self.exited(saying: said)), "\(said)")
        }
    }

    @Test func aToolThatDidNotRunSaysWhichCommand() async {
        await #expect {
            _ = try await Tool.run("/nonexistent/osmates-tool", ["image", "attach"])
        } throws: { error in
            guard let failure = error as? ToolFailure, case .notStarted = failure.end else { return false }
            return failure.command == "/nonexistent/osmates-tool image attach" && !MountedImage.refuses(failure)
        }
    }

    @Test func aToolThatSaysWhyOnStandardOutputIsHeard() async {
        let script = "echo 'Error: Failed to mount the volume'; exit 1"
        await #expect(
            throws: ToolFailure(
                command: "/bin/sh -c '\(script.replacingOccurrences(of: "'", with: #"'\''"#))'", end: .exited(1),
                said: "Error: Failed to mount the volume")
        ) {
            _ = try await Tool.run("/bin/sh", ["-c", script])
        }
    }

    // A seed hdiutil cannot write is the seed's failure, in hdiutil's words.
    @Test func aSeedHdiutilCannotWriteKeepsHdiutilsWords() async throws {
        let iso = FileManager.default.temporaryDirectory.appending(
            path: "osmates-missing-\(UUID().uuidString)/seed.iso")
        let address = try #require(MACAddress("02:05:a7:de:00:02"))
        let seed = CloudInitSeed(instanceID: "instance-1", hostname: "dev", user: "me", macAddress: address)
        await #expect {
            try await SeedImage.write(seed, guestAgent: nil, to: iso)
        } throws: { error in
            guard case StorageError.seedFailed(let reason) = error else { return false }
            return reason.hasPrefix("/usr/bin/hdiutil makehybrid ")
                && reason.hasSuffix(
                    " exited with status 1: hdiutil: makehybrid: error creating output file\n"
                        + "hdiutil: makehybrid failed - No such file or directory")
        }
    }
}
