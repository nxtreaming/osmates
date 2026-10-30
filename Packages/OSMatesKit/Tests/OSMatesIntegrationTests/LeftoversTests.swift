import Darwin
import Foundation
import OSMatesDomain
import Testing

// What a cut osmatesd leaves goes at the next start: an owned clone whose owner ended while it was away, a throwaway
// run's clone, and staged copies cut halfway; machines, snapshots and names OSMates did not make stay (ADR-0124). One
// guest at a time; each test stops osmatesd once.
extension IntegrationTests {
    @Suite(.serialized) struct Leftovers {
        let environment = IntegrationEnvironment.current
        static let library = IntegrationTests.CloudImages.library

        // A stopped Debian source, made without booting.
        func source(_ prefix: String, in environment: IntegrationEnvironment) throws -> String {
            let name = "\(prefix)-\(UUID().uuidString.prefix(6).lowercased())"
            try environment.run(
                environment.cli, "vm", "create", name, "--memory", "2G", "--disk", "8G", "--user", "osmates")
            return name
        }

        func bundle(of name: String, in environment: IntegrationEnvironment) throws -> URL {
            Self.library.appending(
                path: "\(try environment.info(of: name).status.id).osmate", directoryHint: .isDirectory)
        }

        func isListed(_ name: String, in environment: IntegrationEnvironment) throws -> Bool {
            try environment.run(environment.cli, "vm", "list").contains(name)
        }

        // The successor answers, then has had its start's look.
        func successorStarted(_ environment: IntegrationEnvironment) async throws -> ContinuousClock.Instant {
            #expect(
                try await environment.eventually(timeout: .seconds(60)) {
                    (try? environment.run(environment.cli, "vm", "list")) != nil
                })
            let started = ContinuousClock.now
            try await Task.sleep(for: .seconds(5))
            return started
        }

        @Test(.timeLimit(.minutes(10))) func anOwnedCloneWhoseOwnerEndedWhileOsmatesdWasAwayGoes() async throws {
            let environment = try #require(environment)
            let source = try source("left-owned", in: environment)
            defer { environment.remove(source) }
            let owner = Process()
            owner.executableURL = URL(filePath: "/bin/sleep")
            owner.arguments = ["600"]
            try owner.run()
            let clone = "\(source)-owned"
            try environment.run(
                environment.cli, "vm", "clone", source, clone, "--ephemeral", "--owner-pid",
                String(owner.processIdentifier))
            try environment.run(environment.cli, "vm", "start", clone, "--wait", "agent")
            let folder = try bundle(of: clone, in: environment)
            let worker = try #require(try environment.info(of: clone).status.workerProcessIdentifier)
            defer {
                kill(worker, SIGCONT)
                owner.terminate()
                if (try? isListed(clone, in: environment)) == true {
                    _ = try? environment.run(environment.cli, "vm", "stop", clone, "--force")
                    environment.remove(clone)
                }
            }

            try environment.pauseDaemon()
            #expect(kill(worker, SIGSTOP) == 0)
            owner.terminate()
            owner.waitUntilExit()
            try environment.killDaemon()
            let started = try await successorStarted(environment)
            #expect(kill(worker, SIGCONT) == 0, "its worker rejoins after the successor looked at the owner")

            #expect(
                try await environment.eventually(timeout: .seconds(150)) {
                    try !isListed(clone, in: environment) && !FileManager.default.fileExists(atPath: folder.path)
                }, "the clone stopped and was deleted")
            print("The owned clone went \(ContinuousClock.now - started) after the successor started.")
        }

        @Test(.timeLimit(.minutes(10))) func aRunsCloneLeftByAKilledOsmatesdGoes() async throws {
            let environment = try #require(environment)
            let source = try source("left-run", in: environment)
            defer { environment.remove(source) }
            let run = Process()
            run.executableURL = environment.cli
            run.arguments = ["run", source, "--", "sleep", "600"]
            run.standardOutput = FileHandle.nullDevice
            run.standardError = FileHandle.nullDevice
            try run.run()
            defer { run.terminate() }
            var clone: String?
            #expect(
                try await environment.eventually(timeout: .seconds(180)) {
                    clone = try environment.listing().machines.first {
                        $0.status.name.hasPrefix("\(source)-run-") && $0.status.state == .running
                    }?.status.name
                    return clone != nil
                })
            let name = try #require(clone)
            let folder = try bundle(of: name, in: environment)
            defer {
                if (try? isListed(name, in: environment)) == true {
                    _ = try? environment.run(environment.cli, "vm", "stop", name, "--force")
                    environment.remove(name)
                }
            }

            try environment.killDaemon()
            let started = try await successorStarted(environment)

            #expect(
                try await environment.eventually(timeout: .seconds(150)) {
                    try !isListed(name, in: environment) && !FileManager.default.fileExists(atPath: folder.path)
                }, "the run's clone stopped and was deleted")
            print("The run's clone went \(ContinuousClock.now - started) after the successor started.")
        }

        @Test(.timeLimit(.minutes(10))) func leftoversGoAtTheNextStart() async throws {
            let environment = try #require(environment)
            let source = try source("left-cut", in: environment)
            defer { environment.remove(source) }
            try environment.run(environment.cli, "snapshot", "create", source, "--name", "kept")
            let folder = try bundle(of: source, in: environment)
            let cutClone = Self.library.appending(path: ".\(VirtualMachineID()).creating", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: cutClone, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: cutClone) }
            try environment.run(
                URL(filePath: "/bin/cp"), "-c", folder.appending(path: "disk.img").path,
                cutClone.appending(path: "disk.img").path)
            let cutSnapshot = folder.appending(path: "snapshots/.\(UUID().uuidString).creating")
            try FileManager.default.createDirectory(at: cutSnapshot, withIntermediateDirectories: true)
            try environment.run(
                URL(filePath: "/bin/cp"), "-c", folder.appending(path: "disk.img").path,
                cutSnapshot.appending(path: "disk.img").path)
            let saving = folder.appending(path: ".suspended.saving", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: saving, withIntermediateDirectories: true)
            try environment.run(
                URL(filePath: "/usr/sbin/mkfile"), "-n", "1g", saving.appending(path: "memory.bin").path)
            let keep = Self.library.appending(path: "keep-\(UUID().uuidString)", directoryHint: .isDirectory)
            try FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: keep) }
            let copy = "\(source)-copy"
            try environment.run(environment.cli, "vm", "clone", source, copy)
            defer { environment.remove(copy) }

            try environment.killDaemon()
            _ = try await successorStarted(environment)

            #expect(
                try await environment.eventually(timeout: .seconds(30)) {
                    [cutClone, cutSnapshot, saving].allSatisfy { !FileManager.default.fileExists(atPath: $0.path) }
                }, "the cut clone, the staged snapshot and the half-saved suspension went")
            #expect(FileManager.default.fileExists(atPath: keep.path), "a name OSMates did not make stays")
            #expect(try isListed(copy, in: environment) && isListed(source, in: environment))
            let snapshots = try environment.run(environment.cli, "snapshot", "list", source)
            #expect(snapshots.contains("kept"))
        }
    }
}
