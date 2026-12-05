import Foundation
import OSMatesApplication
import OSMatesStorage
import ServiceManagement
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
            #expect(throws: LaunchAgentError.readOnlyVolume) { try registration.register() }
        }
    }

    // ADR-0093 point 9: a registration that waits for the person is told apart from one that failed.
    @Test func aRegistrationThatWaitsForApprovalSaysSo() {
        func failure(_ code: Int) -> NSError { NSError(domain: SMAppServiceErrorDomain, code: code) }
        let error = LaunchAgentRegistration.error(registering:then:)

        #expect(error(nil, .enabled) == nil)
        #expect(error(nil, .requiresApproval) == .requiresApproval, "registered, and waiting for the person")
        #expect(error(failure(kSMErrorLaunchDeniedByUser), .notRegistered) == .requiresApproval)
        #expect(error(failure(kSMErrorInternalFailure), .requiresApproval) == .requiresApproval)
        #expect(error(failure(kSMErrorAlreadyRegistered), .requiresApproval) == .alreadyRegistered)
        guard case .failed = error(failure(kSMErrorInternalFailure), .notRegistered) else {
            Issue.record("another failure reads as approval")
            return
        }
    }

    @Test func itsErrorsSayWhy() {
        let error: any Error = LaunchAgentError.requiresApproval
        #expect(error.localizedDescription == LaunchAgentError.requiresApproval.description)
    }

    // ADR-0106: an account that never registered the agent reads notFound, which is not registered; a bundle without
    // the property list fails the registration.
    @Test func aCleanAccountIsNotRegisteredAndAMissingPropertyListFailsTheRegistration() {
        #expect(LaunchAgentRegistration.status(of: .notFound) == .notRegistered)
        #expect(LaunchAgentRegistration.status(of: .notRegistered) == .notRegistered)
        #expect(LaunchAgentRegistration.status(of: .enabled) == .enabled)
        #expect(LaunchAgentRegistration.status(of: .requiresApproval) == .requiresApproval)
        let missing = NSError(domain: SMAppServiceErrorDomain, code: kSMErrorJobPlistNotFound)
        #expect(LaunchAgentRegistration.error(registering: missing, then: .notRegistered) == .missingFromApp)
    }

    // ADR-0123 point 7: only osmatesd's registration records the build that made it; the login job's records none.
    @Test func onlyOsmatesdsRegistrationRecordsTheBuild() throws {
        let suite = "com.osmates.tests.registration.\(UUID().uuidString)"
        defer { UserDefaults().removePersistentDomain(forName: suite) }
        let app = URL(filePath: "/Applications/OSMates.app")
        let daemon = LaunchAgentRegistration(
            plistName: "com.osmates.OSMates.Daemon.plist", bundleURL: app,
            buildKey: LaunchAgentRegistration.daemonBuildKey, defaultsSuite: suite)
        let login = LaunchAgentRegistration(
            plistName: "com.osmates.OSMates.Login.plist", bundleURL: app, buildKey: nil, defaultsSuite: suite)

        login.recordRegistration(by: "build-login")
        #expect(login.registeredBuild == nil && daemon.registeredBuild == nil)
        daemon.recordRegistration(by: "build-1")
        #expect(daemon.registeredBuild == "build-1" && login.registeredBuild == nil)
        let defaults = try #require(UserDefaults(suiteName: suite))
        #expect(defaults.string(forKey: "RegisteredDaemonBuild") == "build-1")
        #expect(defaults.dictionaryRepresentation().values.contains { $0 as? String == "build-login" } == false)
    }

    // The bundle is read before SMAppService, which this test must never reach.
    @Test func aBundleWithoutThePropertyListSaysToDownloadAgain() throws {
        let plist = "com.osmates.OSMates.Daemon.plist"
        let app = FileManager.default.temporaryDirectory.appending(
            path: "osmates-bundle-\(UUID().uuidString)/OSMates.app")
        try FileManager.default.createDirectory(at: app.appending(path: "Contents"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: app.deletingLastPathComponent()) }

        #expect(!LaunchAgentRegistration.hasPropertyList(plist, in: app))
        #expect(throws: LaunchAgentError.missingFromApp) {
            try LaunchAgentRegistration(plistName: plist, bundleURL: app).register()
        }

        let agents = app.appending(path: LaunchAgentRegistration.agentsFolder)
        try FileManager.default.createDirectory(at: agents, withIntermediateDirectories: true)
        try Data().write(to: agents.appending(path: plist))
        #expect(LaunchAgentRegistration.hasPropertyList(plist, in: app))
    }

    enum DiskImage {
        static func withMounted(_ body: (URL) throws -> Void) throws {
            let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-volume-\(UUID().uuidString)")
            let contents = folder.appending(path: "source/OSMates.app/Contents")
            try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: folder) }
            try Data("OSMates".utf8).write(to: contents.appending(path: "PkgInfo"))
            let image = folder.appending(path: "image.dmg")
            try diskutil([
                "image", "create", "from", "--volumeName", "OSMatesTest", folder.appending(path: "source").path,
                image.path,
            ])
            let mount = try PrivateMountPoint(in: folder)
            try diskutil(["image", "attach", "--readOnly", "--nobrowse", "--mountPoint", mount.url.path, image.path])
            defer {
                try? diskutil(["eject", mount.url.path])
                try? mount.remove()
            }
            try body(mount.url.appending(path: "OSMates.app"))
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
