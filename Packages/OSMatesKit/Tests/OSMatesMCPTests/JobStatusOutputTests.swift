import Foundation
import OSMatesAPI
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesMCP

// job_status gives any kind of job's result, each in the branch its case titles (ADR-0130 point 7).
@Suite(.timeLimit(.minutes(1))) struct JobStatusOutputTests {
    struct TestFailure: Error {}

    let toolbox: VirtualMachineToolbox
    let status = VirtualMachineStatus(id: VirtualMachineID(), name: "dev", state: .running)
    let snapshot = SnapshotRecord(
        name: "clean", includesMemory: false,
        hardware: MachineHardware(cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30, display: nil),
        partitionGrowth: PartitionGrowth(diskSize: 16 << 30, problem: HostileGuest.hostile))
    let transfer = TransferResult(
        destination: "/Users/dat/out.txt", bytes: 4, files: 1, verification: Verification(.verified, "Read back."))

    init() {
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: FakeWorkerLauncher(), library: .fake(),
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1")
        toolbox = VirtualMachineToolbox(
            service: supervisor,
            jobs: JobQueue(service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem()),
            recognizer: FakeTextRecognizer(), openFile: { _ in throw TestFailure() },
            openSource: { _ in throw TestFailure() })
    }

    // A new kind of job fails to build here until it has a sample.
    func sample(_ kind: JobResult.EncodedCase, in folder: URL) throws -> JobResult {
        let exited = GuestProcessState(isRunning: false, exitCode: 0)
        return switch kind {
        case .machine: .machine(MachineDetails(HostileGuest.configuration(name: "dev")))
        case .deleted: .deleted(creation: true)
        case .started:
            .started(
                status, guest: FakeGuestAgent.info,
                readiness: GuestReadiness(network: .connected, clock: .synced(offset: .milliseconds(3))))
        case .suspended: .suspended(status)
        case .snapshot: .snapshot(snapshot)
        case .reverted: .reverted(RevertResult(status: status, savedBefore: snapshot))
        case .process: .process(exited)
        case .run: .run(RunResult(clone: "dev-run-1", machine: VirtualMachineID(), exit: exited, copiedOut: [transfer]))
        case .transfer: .transfer(transfer)
        case .clipboard: .clipboard(ClipboardFileCopy(paths: [HostileGuest.hostile], bytes: 12))
        case .compaction:
            .compaction(
                DiskCompaction(
                    extentsBefore: 9_000, extentsAfter: 3, bytesWritten: 8 << 30, elapsed: .milliseconds(41_600)))
        case .diskGrowth:
            .diskGrowth(
                DiskGrowthResult(before: 8 << 30, after: 16 << 30, askedGuestAgain: false, elapsed: .milliseconds(900)))
        case .workspace:
            .workspace(
                WorkspaceRecord(
                    folder: "/Users/dat/work", guestPath: "/root/work", isGitWorkTree: true, files: 1, bytes: 1))
        case .workspaceDiff: .workspaceDiff(try GuestDataMarkingTests.hostileDiff(in: folder, returnPaths: 3))
        case .exported:
            .exported(DiskExportResult(machine: "dev", disk: 2, format: .qcow2, virtualSize: 8 << 30, written: 1 << 30))
        case .moved:
            .moved(
                MachineMoveResult(
                    machine: "dev", from: "Macintosh HD", to: "Samsung T7", copiedBytes: 8 << 30,
                    note: "If dev starts on another Mac, it gets a new identity there, and iCloud in it asks you to "
                        + "sign in again."))
        case .macOSUpdate:
            .macOSUpdate(
                MacOSUpdateResult(
                    machine: "mac", version: try #require(MacOSVersion("27.0.1")),
                    items: [
                        SoftwareUpdateItem(
                            label: "macOS 27.2-26B123", title: "macOS 27.2", version: MacOSVersion("27.2"),
                            size: 6_067_473 << 10)
                    ], snapshot: snapshot, account: "ana", outcome: .updated(to: try #require(MacOSVersion("27.2")))))
        case .firmwareUpdate:
            .firmwareUpdate(
                FirmwareUpdateResult(
                    machine: "win", from: nil,
                    to: FirmwareRecord(version: "2025.02-8+deb13u2", sha256: String(repeating: "b", count: 64)),
                    updated: true, snapshot: SnapshotReference(snapshot), bitLocker: .notNeeded(.noTPMProtector)))
        case .imageCacheMoved:
            .imageCacheMoved(
                ImageCacheMoveResult(
                    status: ImageCacheStatus(
                        folder: "/Volumes/Samsung T7/OSMates Images", isDefault: false, volume: "Samsung T7",
                        downloadsTo: "/Volumes/Samsung T7/OSMates Images", size: 18 << 30),
                    copiedBytes: 18 << 30, items: 2))
        case .pushed:
            .pushed(
                ImagePushResult(
                    template: "base", reference: "ghcr.io/acme/base:latest",
                    digest: "sha256:" + String(repeating: "a", count: 64),
                    chunks: 120, uploadedChunks: 3, uploadedBytes: 96 << 20, size: 3840 << 20,
                    elapsed: .milliseconds(9_120)))
        case .pulled:
            .pulled(
                ImagePullResult(
                    template: MachineDetails(HostileGuest.configuration(name: "base")),
                    reference: "ghcr.io/acme/base:latest", digest: "sha256:" + String(repeating: "a", count: 64),
                    chunks: 120, downloadedChunks: 120, downloadedBytes: 3840 << 20, elapsed: .milliseconds(61_400)))
        }
    }

    @Test(arguments: JobResult.EncodedCase.allCases)
    func aSucceededJobMeetsItsBranch(_ kind: JobResult.EncodedCase) async throws {
        let folder = FileManager.default.temporaryDirectory.appending(path: "job-status-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let result = try sample(kind, in: folder)
        #expect(result.encodedCase == kind)
        let rendered = try await toolbox.render(
            JobStatus(
                id: JobID(), kind: .execute, summary: "Run true in dev", machine: "dev", state: .succeeded,
                result: result))
        ToolResultCheck.check(rendered, tool: "job_status")

        let whole = try ToolOutputs.output(of: "job_status")
        var branch = try #require(whole.anyOf?.first { $0.title == kind.rawValue })
        branch.definitions = whole.definitions
        let structured = try #require(rendered.structuredContent)
        let violations = try SchemaValidator(branch).violations(of: JSONEncoder().encode(structured), mode: .strict)
        #expect(violations.isEmpty, "\(kind): \(violations)")
    }

    @Test func everyCaseAndTheHandleHaveABranch() throws {
        let whole = try ToolOutputs.output(of: "job_status")
        #expect(
            whole.anyOf?.compactMap(\.title)
                == [JobState.running.rawValue] + JobResult.EncodedCase.allCases.map(\.rawValue))
    }
}
