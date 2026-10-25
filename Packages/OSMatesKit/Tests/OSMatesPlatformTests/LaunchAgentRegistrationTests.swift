import Foundation
import Testing

@testable import OSMatesPlatform

// Real disk images, mounted read-only as a downloaded release is.
@Suite(.serialized, .timeLimit(.minutes(2))) struct LaunchAgentRegistrationTests {
    @Test func theTemporaryFolderIsNotReadOnly() {
        #expect(!LaunchAgentRegistration.isOnReadOnlyVolume(FileManager.default.temporaryDirectory))
    }

    @Test func anAppOnADiskImageIsOnAReadOnlyVolume() throws {
        try DiskImage.withMounted { app in
            #expect(LaunchAgentRegistration.isOnReadOnlyVolume(app))
        }
    }

    // The check comes before SMAppService, which this test must never reach.
    @Test func refusesToRegisterFromADiskImage() throws {
        try DiskImage.withMounted { app in
            let registration = LaunchAgentRegistration(plistName: "com.osmates.OSMates.Daemon.plist", bundleURL: app)
            try #require(registration.isOnReadOnlyVolume)
            #expect {
                try registration.register()
            } throws: { error in
                guard case .readOnlyVolume(let refused) = error as? LaunchAgentRegistration.RegistrationError else {
                    return false
                }
                return refused == app
            }
        }
    }

    enum DiskImage {
        static func withMounted(_ body: (URL) throws -> Void) throws {
            let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-volume-\(UUID().uuidString)")
            let contents = folder.appending(path: "source/OSMates.app/Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try Data("OSMates".utf8).write(to: contents.appending(path: "PkgInfo"))
            let image = folder.appending(path: "image.dmg")
            let mount = folder.appending(path: "mount")
            try diskutil([
                "image", "create", "from", "--volumeName", "OSMatesTest", folder.appending(path: "source").path,
                image.path,
            ])
            try diskutil(["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", mount.path, image.path])
            defer { try? diskutil(["eject", mount.path]) }
            try body(mount.appending(path: "OSMates.app"))
        }

        // The suite's time limit cannot end a call that blocks, and DiskArbitration can stall an attach or an eject.
        private static func diskutil(_ arguments: [String]) throws {
            let command = "diskutil \(arguments.joined(separator: " "))"
            let process = Process()
            process.executableURL = URL(filePath: "/usr/sbin/diskutil")
            process.arguments = arguments
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            let exited = DispatchSemaphore(value: 0)
            process.terminationHandler = { _ in exited.signal() }
            try process.run()
            let finished = exited.wait(timeout: .now() + 30) == .success
            if !finished {
                process.terminate()
            }
            try #require(finished, "\(command) did not finish in 30 seconds")
            try #require(process.terminationStatus == 0, "\(command)")
        }
    }
}
