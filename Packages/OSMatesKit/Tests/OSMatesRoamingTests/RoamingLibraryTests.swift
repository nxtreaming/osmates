import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesStorage
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesImages

// Two Macs, each with its machine library on disk, its supervisor and its keychain, over one bucket in the test
// process: a Windows machine's enable, checkpoint and park, its move to the other Mac with its sealed TPM, a forced move
// back, the Mac that slept finding its copy a fork, a checkpoint at shutdown and history (ADR-0260 points 8 to 12, 16
// and 25).
@Suite(.timeLimit(.minutes(1))) final class RoamingLibraryTests {
    typealias Mac = RoamingTests.Mac

    let root: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.appending(
            path: "osmates-roaming-library-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: root)
    }

    // One Mac's library, the supervisor over it and its roaming, whose bundles are the library's.
    struct Place {
        let store: FileMachineStore
        let library: MachineLibrary
        let supervisor: VirtualMachineSupervisor
        let launcher: FakeWorkerLauncher
        let mac: Mac
        let noted: FakeMachineEventSink
        // The supervisor's trail; the Mac has roaming's.
        let trail: FakeAuditRecorder

        var roaming: Roaming { mac.roaming }

        func machine(_ name: String) async throws -> MachineConfiguration {
            try await library.machine(named: name)
        }

        func bundle(_ name: String) async throws -> MachineBundle {
            store.bundle(for: try await machine(name).id)
        }
    }

    // `after` is the same Mac before its osmatesd stopped, whose files and records this one finds.
    func place(
        _ name: String, keptCheckpoints: Int = 7, comparesMarksEvery: Int = 1, after stopped: Place? = nil,
        files: (FileMachineStore) -> any RoamingBundleFiles = { FileRoamingBundleFiles(store: $0) }
    ) async -> Place {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        let store = FileMachineStore(
            library: folder.appending(path: "Machines", directoryHint: .isDirectory),
            sshConfiguration: folder.appending(path: "SSH/config"))
        let keys = stopped?.mac.keys ?? FakeDeviceKeyStore()
        let library = MachineLibrary.fake(store: store, deviceKeys: keys)
        let launcher = FakeWorkerLauncher()
        let trail = FakeAuditRecorder()
        let supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher, library: library,
            hostNetwork: FakeHostNetwork(), processes: FakeProcessMonitor(), processIdentifier: 1, version: "1",
            audit: trail)
        let mac = Mac(
            name, keptCheckpoints: keptCheckpoints, comparesMarksEvery: comparesMarksEvery, keys: keys,
            bundles: LibraryRoamingBundles(
                supervisor: supervisor, files: files(store), libtpmsProfile: "default-v1"), after: stopped?.mac)
        await supervisor.followRoaming(with: mac.roaming)
        let noted = FakeMachineEventSink()
        await supervisor.notify(with: noted)
        return Place(
            store: store, library: library, supervisor: supervisor, launcher: launcher, mac: mac, noted: noted,
            trail: trail)
    }

    static let chunk = RoamingMachineTests.chunk
    static let blob = Data("libtpms permanent state".utf8)

    // A Windows machine on the engine, its disk 16 chunks with two written, and a TPM state an earlier build left plain.
    func windows(_ name: String, on place: Place) async throws -> MachineConfiguration {
        let machine = MachineConfiguration(
            name: name, operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "me"))
        let staging = try await place.store.stage(machine)
        try FileHandle(forWritingTo: staging.rootDisk).truncate(atOffset: UInt64(16 * Self.chunk))
        try await place.store.commitStaged(machine.id)
        let bundle = place.store.bundle(for: machine.id)
        try write(Data(repeating: 1, count: Self.chunk), to: bundle.rootDisk, at: 0)
        try write(Data(repeating: 2, count: Self.chunk), to: bundle.rootDisk, at: UInt64(5 * Self.chunk))
        try Data("nvram".utf8).write(to: bundle.variableStore)
        try Data("firmware".utf8).write(to: bundle.firmwareCode)
        try FileManager.default.createDirectory(at: bundle.tpmState, withIntermediateDirectories: true)
        try TPMStateFile.plainFile(Self.blob).write(to: Self.tpmFile(bundle))
        return machine
    }

    static func tpmFile(_ bundle: MachineBundle) -> URL {
        bundle.tpmState.appending(path: TPMStateFile.fileName(TPMStateFile.permanentName))
    }

    func write(_ data: Data, to file: URL, at offset: UInt64) throws {
        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seek(toOffset: offset)
        try handle.write(contentsOf: data)
    }

    // The TPM's state as this Mac's key protector opens it, nil when either is missing or doesn't open.
    static func openedState(
        in bundle: MachineBundle, snapshot: SnapshotRecord? = nil, of id: VirtualMachineID, by mac: Mac
    ) throws -> Data? {
        let folder = snapshot.map { bundle.snapshot($0.id).tpmState } ?? bundle.tpmState
        let file = folder.appending(path: TPMStateFile.fileName(TPMStateFile.permanentName))
        guard let json = try? Data(contentsOf: bundle.keyProtector), let state = try? Data(contentsOf: file) else {
            return nil
        }
        let device = try mac.device
        let keys = try KeyProtector(json: json).keys(kid: device.recipient.kid, key: device.agreementKey)
        return try? TPMStateFile.opened(
            state, named: TPMStateFile.permanentName, with: TPMSeal(keys.newest, machine: id))
    }

    static func problem(_ body: () async throws -> some Any) async -> RoamingProblem? {
        await RoamingMachineTests.problem(body)
    }

    // The machine's events once one is as `matches` says.
    static func events(
        of name: String, on place: Place, until matches: @escaping @Sendable (VirtualMachineEvent.Kind) -> Bool
    ) async throws -> [VirtualMachineEvent.Kind] {
        let noted = place.noted
        #expect(await noted.changes.until { _ in noted.events.contains { $0.name == name && matches($0.kind) } })
        return try await place.supervisor.events(after: nil, of: name, waiting: .zero).map(\.kind)
    }

    func following(_ place: Place) -> Task<Void, Never> {
        let jobs = JobQueue(
            service: place.supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(),
            roaming: place.roaming)
        return Task { await place.roaming.followRuns(jobs: jobs) }
    }

    static func state(
        _ state: VirtualMachineState, _ detail: FailureReason? = nil, of machine: MachineConfiguration, on place: Place,
        _ sequence: UInt64
    ) {
        place.roaming.note(
            VirtualMachineEvent(
                sequence: sequence, machine: machine.id, name: machine.name, kind: .state(state, detail: detail)))
    }

    // Roaming's gate, with a start held after it noted its run until `release`, where the start's awaits before its
    // record can leave it.
    final class HeldStart: RoamingRuns {
        let roaming: Roaming
        let reached = CountWatch()
        private let released: AsyncStream<Void>
        private let releasing: AsyncStream<Void>.Continuation

        init(_ roaming: Roaming) {
            self.roaming = roaming
            (released, releasing) = AsyncStream.makeStream()
        }

        func release() {
            releasing.finish()
        }

        func allowStart(_ machine: MachineConfiguration) async throws {
            try await roaming.allowStart(machine)
        }

        func noteRun(of machine: MachineConfiguration, marksChanges: Bool) async throws -> DiskChanges? {
            let changes = try await roaming.noteRun(of: machine, marksChanges: marksChanges)
            reached.add()
            for await _ in released {}
            return changes
        }

        func refuseElsewhere(_ machine: MachineConfiguration) async throws {
            try await roaming.refuseElsewhere(machine)
        }

        func allowSalvage(of machine: MachineConfiguration) async throws {
            try await roaming.allowSalvage(of: machine)
        }

        func kept(_ machine: MachineConfiguration) async -> RoamingMachineStatus? {
            await roaming.kept(machine)
        }

        func serviceStatus() async -> RoamingServiceStatus {
            await roaming.serviceStatus()
        }
    }

    func held(_ place: Place, starting name: String) async throws -> (HeldStart, Task<VirtualMachineStatus, any Error>)
    {
        let held = HeldStart(place.roaming)
        await place.supervisor.followRoaming(with: held)
        let start = Task { try await place.supervisor.startMachine(named: name) }
        #expect(await held.reached.until { $0 > 0 })
        return (held, start)
    }

    // The app reads the shutdown checkpoint's setting and whether this Mac has a store from osmatesd's status.
    @Test func osmatesdsStatusSaysHowRoamingIsSetUp() async throws {
        let a = await place("Studio")
        #expect(try await a.supervisor.status().roaming == RoamingServiceStatus(checkpointsAtShutdown: true, stores: 0))

        _ = try await RoamingMachineTests.store(a.mac)
        _ = try await a.roaming.roaming(.setCheckpointAtShutdown(false))

        let status = try await a.supervisor.status()
        #expect(status.roaming == RoamingServiceStatus(checkpointsAtShutdown: false, stores: 1))
    }

    // A roam job is the machine's in the listing while it runs, whoever started it.
    @Test func aRoamJobIsTheMachinesWhileItRuns() async throws {
        let a = await place("Studio")
        _ = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        _ = try await a.mac.enable("win")
        let jobs = JobQueue(
            service: a.supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(), roaming: a.roaming)

        var job = try await jobs.startJob(.roam(.park(machine: "win")))
        while !job.state.isFinal {
            job = try await jobs.job(job.id, waiting: .seconds(5))
        }

        #expect(job.state == .succeeded)
        let events = try await a.supervisor.events(after: nil, of: "win", waiting: .zero).map(\.kind)
        #expect(events.contains(.roamStarted(job: job.id)) && events.contains(.roamEnded(at: .parked)))
        #expect(try await a.supervisor.library(includingSpace: false).machines.first?.roam == nil)
    }

    // A move here by the stored name is no roam job of a machine of the library that doesn't roam and has that name.
    @Test func aMoveHereIsntTheRoamJobOfAMachineThatSharesItsName() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        _ = try await RoamingMachineTests.store(a.mac, b.mac)
        _ = try await windows("win", on: a)
        _ = try await a.mac.enable("win")
        _ = try await a.mac.park("win")
        _ = try await windows("win", on: b)
        let jobs = JobQueue(
            service: b.supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem(), roaming: b.roaming)

        var job = try await jobs.startJob(.roam(.moveHere(machine: "win", name: "win-2", volume: nil, force: nil)))
        while !job.state.isFinal {
            job = try await jobs.job(job.id, waiting: .seconds(5))
        }

        let events = try await b.supervisor.events(after: nil, of: "win", waiting: .zero).map(\.kind)
        #expect(!events.contains(.roamStarted(job: job.id)))
    }

    @Test func aWindowsMachineMovesWithItsSealedTPMAndItsParkedCopyIsRefused() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        let fake = try await RoamingMachineTests.store(a.mac, b.mac)
        let machine = try await windows("win", on: a)
        let aBundle = a.store.bundle(for: machine.id)

        let enabled = try await a.mac.enable("win")

        #expect(enabled.place == .thisMac && enabled.sequence == 1)
        #expect(try TPMStateFile.version(of: Data(contentsOf: Self.tpmFile(aBundle))) == 2, "sealed before it went")
        #expect(try Self.openedState(in: aBundle, of: machine.id, by: a.mac) == Self.blob)
        #expect(try await a.machine("win").roaming?.mac == (try a.mac.me))
        try await a.roaming.noteRun(of: try await a.machine("win"))
        try write(Data(repeating: 3, count: Self.chunk), to: aBundle.rootDisk, at: UInt64(9 * Self.chunk))

        let parked = try await a.mac.park("win")

        #expect(parked.place == .parked && parked.sequence == 3)
        #expect(!FileManager.default.fileExists(atPath: aBundle.tpmState.path))
        #expect(!FileManager.default.fileExists(atPath: aBundle.keyProtector.path))
        let left = try await a.machine("win")
        #expect(left.roaming?.mac == nil && left.sealedTPM == true)
        let snapshots = try await a.library.snapshots(of: left).map(\.origin)
        #expect(snapshots == [.checkpoint(sequence: 1), .checkpoint(sequence: 2)])
        await #expect(throws: ServiceError.roaming(.parked(machine: "win"))) {
            _ = try await a.supervisor.createSnapshot(of: "win", named: nil, includingMemory: false, force: false)
        }
        await #expect(throws: ServiceError.roaming(.parked(machine: "win"))) {
            _ = try await a.supervisor.startMachine(named: "win")
        }

        let moved = try await b.mac.moveHere(enabled.roamingID)

        #expect(moved.place == .thisMac && moved.sequence == 4 && moved.machine == "win")
        let arrived = try await b.machine("win")
        let bBundle = b.store.bundle(for: machine.id)
        let bMe = try b.mac.me
        #expect(arrived.id == machine.id && arrived.roaming?.mac == bMe && arrived.sealedTPM == true)
        #expect(arrived.generation != nil && arrived.generation?.value != left.generation?.value)
        #expect(try Data(contentsOf: bBundle.rootDisk) == Data(contentsOf: aBundle.rootDisk))
        #expect(try Data(contentsOf: bBundle.variableStore) == Data("nvram".utf8))
        #expect(try Data(contentsOf: bBundle.firmwareCode) == Data("firmware".utf8))
        #expect(try Self.openedState(in: bBundle, of: machine.id, by: b.mac) == Self.blob)
        #expect(try await b.library.snapshots(of: arrived).map(\.origin) == [.received(sequence: 2)])
        #expect(!FileManager.default.fileExists(atPath: bBundle.roamingRun.path), "the received state is its index's")
        try await b.roaming.allowStart(arrived)
        let kept = try #require(await b.roaming.kept(arrived))
        #expect(kept.place == .thisMac && kept.sequence == 4 && kept.macName == "Air")
        #expect(await a.roaming.kept(left)?.place == .parked, "as A last read it")
        #expect(try await a.mac.status().map(\.place) == [.anotherMac])
        let seen = try #require(await a.roaming.kept(left))
        #expect(seen.place == .anotherMac && seen.macName == "Air" && seen.sequence == 4)
        #expect(try RoamingMachineTests.pointer(fake, enabled.roamingID).mac == (try b.mac.me))
    }

    // A parked copy whose pointer is gone is the machine's only copy, and a clone keeps its disks as a machine of this
    // Mac with a new TPM, since the park deleted the TPM's state; while the pointer is there it's refused (ADR-0260
    // points 6 and 17).
    @Test func aParkedCopyWhosePointerIsGoneIsKeptByAClone() async throws {
        let a = await place("Studio")
        let fake = try await RoamingMachineTests.store(a.mac)
        let machine = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        _ = try await a.mac.park("win")
        let parked = ServiceError.roaming(.parked(machine: "win"))

        await #expect(throws: parked) {
            _ = try await a.supervisor.cloneMachine(CloneRequest(source: "win", name: "kept", tpm: .replace))
        }

        fake.delete(at: RoamingMachineTests.pointerKey(roamingID))

        await #expect(throws: ServiceError.self) {
            _ = try await a.supervisor.cloneMachine(CloneRequest(source: "win", name: "kept", tpm: .copy))
        }
        let snapshot = try #require(try await a.library.snapshots(of: try await a.machine("win")).first)
        await #expect(throws: parked) {
            _ = try await a.supervisor.cloneMachine(CloneRequest(source: "win", snapshot: snapshot.name, name: "kept"))
        }
        let kept = try await a.supervisor.cloneMachine(CloneRequest(source: "win", name: "kept"))

        let clone = try await a.machine("kept")
        #expect(kept.name == "kept" && clone.id != machine.id)
        #expect(clone.roaming == nil && clone.sealedTPM == nil)
        let source = a.store.bundle(for: machine.id)
        #expect(try Data(contentsOf: a.store.bundle(for: clone.id).rootDisk) == Data(contentsOf: source.rootDisk))
        #expect(try await a.machine("win").roaming?.mac == nil, "the copy stays parked")
    }

    // A checkpoint that stopped while it sent, a first one too, leaves no snapshot of a checkpoint: the one that goes on
    // takes its own, and the trail says why each went (ADR-0260 point 9, ADR-0079).
    @Test func aCheckpointThatStoppedLeavesNoSnapshot() async throws {
        let a = await place("Studio")
        _ = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        func stopped(_ request: RoamingRequest) async {
            let sending = Task {
                try await a.roaming.roaming(request) { progress in
                    if (progress.fraction ?? 0) > 0 { withUnsafeCurrentTask { $0?.cancel() } }
                }
            }
            _ = await sending.result
        }
        func origins() async throws -> [SnapshotOrigin] {
            try await a.library.snapshots(of: try await a.machine("win")).map(\.origin)
        }

        await stopped(.enable(machine: "win", store: "home"))
        #expect(try await origins().isEmpty)
        _ = try await a.mac.enable("win")
        await stopped(.checkpoint(machine: "win"))

        #expect(try await origins() == [.checkpoint(sequence: 1)])
        let discarded = a.trail.notes.compactMap { note -> (SnapshotOrigin, Bool)? in
            if case .checkpointDiscarded(_, let snapshot, let interrupted) = note {
                (snapshot.origin, interrupted)
            } else {
                nil
            }
        }
        #expect(discarded.map(\.0) == [.checkpoint(sequence: 1), .checkpoint(sequence: 2)])
        #expect(discarded.allSatisfy { !$0.1 })
        _ = try await a.mac.checkpoint("win")
        #expect(try await origins() == [.checkpoint(sequence: 1), .checkpoint(sequence: 2)])
    }

    // Each way a checkpoint's pointer write may have reached the store: refused, its answer lost after or before the
    // store took it, or the job stopped once the store took it and before its answer came.
    enum PointerAnswer: CaseIterable, Sendable {
        case refused, lostAfterLanding, lost, cancelled
    }

    // A checkpoint whose pointer write may have landed keeps its snapshot, which that pointer may name, and the next
    // checkpoint keeps it too (ADR-0260 points 6 and 9).
    @Test(arguments: PointerAnswer.allCases)
    func aCheckpointWhosePointerMayHaveLandedKeepsItsSnapshot(_ answer: PointerAnswer) async throws {
        let a = await place("Studio")
        let fake = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        await a.roaming.historiesEnded()
        let key = RoamingMachineTests.pointerKey(roamingID)
        let sending = Mutex<Task<RoamingReply, any Error>?>(nil)
        switch answer {
        case .refused: fake.failNext([.status(403)], method: "PUT", at: key)
        case .lostAfterLanding:
            fake.failNext(
                [.lostAnswer(committed: true)]
                    + Array(repeating: .lostAnswer(committed: false), count: S3Client.attempts - 1),
                method: "PUT", at: key)
        case .lost:
            fake.failNext(
                Array(repeating: .lostAnswer(committed: false), count: S3Client.attempts), method: "PUT", at: key)
        case .cancelled:
            fake.failNext([.lostAnswer(committed: true)], method: "PUT", at: key)
            fake.before("PUT", at: key) { sending.withLock { $0?.cancel() } }
        }
        let checkpoint = Task { try await a.roaming.roaming(.checkpoint(machine: "win")) { _ in } }
        sending.withLock { $0 = checkpoint }
        _ = await checkpoint.result
        let record = try #require(a.mac.record(roamingID))
        #expect(record.unresolved.count == 1 || record.pointer?.sequence == 2, "the write is unresolved or landed")
        let kept = try await a.library.snapshots(of: try await a.machine("win"))
        #expect(kept.map(\.origin) == [.checkpoint(sequence: 1), .checkpoint(sequence: 2)])

        _ = try await a.mac.checkpoint("win")

        let after = try await a.library.snapshots(of: try await a.machine("win")).map(\.id)
        #expect(after.starts(with: kept.map(\.id)) && after.count == 3)
        #expect(!a.trail.notes.contains { if case .checkpointDiscarded = $0 { true } else { false } })
    }

    // How a machine goes on after osmatesd stopped while it sent a checkpoint.
    enum AfterTheStop: CaseIterable, Sendable {
        case checkpoint, disable, disableHere
    }

    // A checkpoint that osmatesd stopped during, before its pointer, leaves its snapshot, which this Mac's record names:
    // the machine's next checkpoint or disable here deletes it, and the trail says why (ADR-0260 point 9).
    @Test(arguments: AfterTheStop.allCases)
    func theSnapshotOfACheckpointOsmatesdStoppedDuringGoesNext(_ next: AfterTheStop) async throws {
        let hanging = HangingFiles.Switch()
        let a = await place("Studio", files: { HangingFiles($0, hanging) })
        _ = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        _ = try await a.mac.enable("win")
        await a.roaming.historiesEnded()
        hanging.isOn = true
        let stopped = Task { try await a.roaming.roaming(.checkpoint(machine: "win")) { _ in } }
        _ = await hanging.reads.until { $0 > 0 }
        let left = try #require(try await a.library.snapshots(of: try await a.machine("win")).last)
        #expect(left.origin == .checkpoint(sequence: 2))

        let b = await place("Studio", after: a)
        switch next {
        case .checkpoint: _ = try await b.mac.checkpoint("win")
        case .disable: _ = try await b.roaming.roaming(.disable(machine: "win", local: false))
        case .disableHere: _ = try await b.roaming.roaming(.disable(machine: "win", local: true))
        }

        let after = try await b.library.snapshots(of: try await b.machine("win"))
        #expect(!after.map(\.id).contains(left.id))
        #expect(
            after.map(\.origin) == [.checkpoint(sequence: 1)] + (next == .checkpoint ? [.checkpoint(sequence: 2)] : []))
        let discarded = b.trail.notes.compactMap { note -> (UUID, Bool)? in
            if case .checkpointDiscarded(_, let snapshot, let interrupted) = note {
                (snapshot.id, interrupted)
            } else {
                nil
            }
        }
        #expect(discarded.map(\.0) == [left.id] && discarded.allSatisfy(\.1))
        withExtendedLifetime(stopped) {}
    }

    // The bundle names this Mac last, so one whose enable stopped looks parked: what to do about it is another thing
    // (ADR-0260 point 12).
    @Test func eachRequestOfAMachineWhoseEnableStoppedSaysSo() async throws {
        let a = await place("Studio")
        _ = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        _ = try await a.supervisor.createSnapshot(of: "win", named: "before", includingMemory: false, force: false)
        let enabling = Task {
            try await a.roaming.roaming(.enable(machine: "win", store: "home")) { progress in
                if (progress.fraction ?? 0) > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        _ = await enabling.result
        let (supervisor, stopped) = (a.supervisor, RoamingProblem.enableStopped(store: "home", machine: "win"))

        #expect(await Self.problem { try await supervisor.startMachine(named: "win") } == stopped)
        #expect(
            await Self.problem {
                try await supervisor.createSnapshot(of: "win", named: nil, includingMemory: false, force: false)
            } == stopped)
        #expect(await Self.problem { try await supervisor.revert("win", to: "before") } == stopped)
        #expect(
            await Self.problem {
                try await supervisor.growDisk(named: "win", to: 128 << 30, job: JobID()) { _ in }
            } == stopped)
        #expect(
            await Self.problem {
                try await supervisor.change(.rename(name: "other", hostName: nil), of: "win")
            } == stopped)
        #expect(
            await Self.problem {
                try await supervisor.cloneMachine(CloneRequest(source: "win", name: "other", tpm: .copy))
            } == stopped)

        _ = try await a.mac.enable("win")
        _ = try await supervisor.change(.rename(name: "other", hostName: nil), of: "win")
        #expect(try await a.machine("other").roaming?.mac == (try a.mac.me))
    }

    // The machine's key protector and TPM state as another Mac left them, sealed to that Mac and to a recovery key this
    // Mac doesn't keep, whose secret comes back.
    func fromElsewhere(_ name: String, on place: Place) async throws -> Data {
        let machine = try await place.machine(name)
        let bundle = place.store.bundle(for: machine.id)
        let elsewhere = try FakeDeviceKeyStore().deviceKeys()
        let secret = RecoveryKey.makeSecret()
        let recovery = RecoveryRecipient(try #require(RecoveryKey(secret)))
        let keys = MachineKeys.make()
        try KeyProtector.seal(
            keys, machine: machine.id, to: [elsewhere.recipient, try recovery.recipient()],
            signedBy: elsewhere.signingKey
        ).encoded().write(to: bundle.keyProtector)
        let state = try TPMStateFile.sealed(
            Self.blob, named: TPMStateFile.permanentName, with: TPMSeal(keys.newest, machine: machine.id))
        try state.write(to: Self.tpmFile(bundle))
        return secret
    }

    // ADR-0260 point 15: the machine's keys are read before the enable records anything.
    @Test func anEnableOfATPMThisMacCantOpenLeavesTheMachineAsItWas() async throws {
        let a = await place("Studio")
        _ = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        _ = try await fromElsewhere("win", on: a)

        await #expect(throws: ServiceError.tpmKeyUnavailable(machine: "win")) { try await a.mac.enable("win") }

        #expect(try await a.machine("win").roaming == nil)
        await #expect(throws: ServiceError.tpmKeyUnavailable(machine: "win")) {
            try await a.supervisor.startMachine(named: "win")
        }
    }

    enum WayOut: CaseIterable {
        case recoveryKey, newTPM, stopRoamingHere
    }

    // An enable that an earlier build let stop on a key protector this Mac can't open: its recovery key or a new TPM
    // lets the enable go on, and Stop Roaming on This Mac Only leaves a machine that doesn't roam (ADR-0260 point 16).
    @Test(arguments: WayOut.allCases)
    func aMachineWhoseEnableStoppedOnItsTPMGetsOut(_ way: WayOut) async throws {
        let a = await place("Studio")
        _ = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        let enabling = Task {
            try await a.roaming.roaming(.enable(machine: "win", store: "home")) { progress in
                if (progress.fraction ?? 0) > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        _ = await enabling.result
        let secret = try await fromElsewhere("win", on: a)
        #expect(
            await Self.problem { try await a.supervisor.startMachine(named: "win") }
                == .enableStopped(store: "home", machine: "win"))

        switch way {
        case .recoveryKey:
            try await a.supervisor.authorizeTPM(of: "win", with: .recoveryKey, recoveryKey: secret)
            _ = try await a.mac.enable("win")
            #expect(try await a.machine("win").roaming?.mac == (try a.mac.me))
        case .newTPM:
            try await a.supervisor.authorizeTPM(of: "win", with: .newTPM, recoveryKey: nil)
            _ = try await a.mac.enable("win")
            #expect(try await a.machine("win").roaming?.mac == (try a.mac.me))
        case .stopRoamingHere:
            _ = try await a.roaming.roaming(.disable(machine: "win", local: true))
            #expect(try await a.machine("win").roaming == nil)
            await #expect(throws: ServiceError.tpmKeyUnavailable(machine: "win")) {
                try await a.supervisor.startMachine(named: "win")
            }
            try await a.supervisor.authorizeTPM(of: "win", with: .recoveryKey, recoveryKey: secret)
        }
    }

    @Test func aForcedMoveTakesTheMachineBackAndTheMacThatSleptFindsAFork() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        _ = try await RoamingMachineTests.store(a.mac, b.mac)
        let machine = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        _ = try await a.mac.park("win")
        let moved = try await b.mac.moveHere(roamingID)
        await b.roaming.historiesEnded()
        let bMac = try b.mac.me

        let forced = try await a.mac.moveHere(
            roamingID, force: RoamingPointer.Force(mac: bMac, sequence: try #require(moved.sequence)))

        #expect(forced.place == .thisMac && forced.sequence == 5)
        let back = try await a.machine("win")
        #expect(back.roaming?.mac == (try a.mac.me))
        let aBundle = a.store.bundle(for: machine.id)
        #expect(try Self.openedState(in: aBundle, of: machine.id, by: a.mac) == Self.blob)
        let origins = try await a.library.snapshots(of: back).map(\.origin)
        #expect(origins == [.checkpoint(sequence: 1), .checkpoint(sequence: 2), .received(sequence: 2)], "\(origins)")
        try await a.roaming.allowStart(back)

        let woke = try await b.machine("win")
        try await b.roaming.noteRun(of: woke)
        let movedAway = await Self.problem { try await b.mac.checkpoint("win") }
        #expect(movedAway == .movedAway(store: "home", machine: "win", to: "Studio"))
        let run = b.store.bundle(for: machine.id).roamingRun
        #expect(FileManager.default.fileExists(atPath: run.path), "its index no longer describes its disks")
        let refused = await Self.problem { try await b.supervisor.startMachine(named: "win") }
        #expect(refused == .movedAway(store: "home", machine: "win", to: nil))
        #expect(try await b.mac.status().map(\.place) == [.fork])
        #expect(await b.roaming.kept(woke)?.place == .fork)
    }

    // Someone with the store's credential deletes the epoch Studio made and Air makes another of its number: Studio,
    // a fork that moves back, takes Air's key, and its snapshots still open (ADR-0260 point 15).
    @Test func aForkWhoseEpochTheStoreLostOpensItsSnapshotsAfterItMovesBack() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        let mini = Mac("Mini")
        let fake = try await RoamingMachineTests.store(a.mac, b.mac, mini)
        let machine = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        await a.roaming.historiesEnded()
        let protector = RoamingTests.key(RoamingObjectKey.keyProtector(roamingID, epoch: 3))
        _ = try await a.mac.remove(mini)
        fake.failNext([.status(403)], method: "PUT", at: RoamingMachineTests.pointerKey(roamingID))
        _ = await Self.problem { try await a.mac.checkpoint("win") }
        let first = try #require(fake.object(at: protector))
        fake.delete(at: protector)
        _ = try await b.mac.moveHere(roamingID, force: RoamingPointer.Force(mac: try a.mac.me, sequence: 1))
        let sent = try await b.mac.checkpoint("win")
        await b.roaming.historiesEnded()
        #expect(fake.object(at: protector).map { $0 != first } == true)

        _ = try await a.mac.moveHere(
            roamingID, force: RoamingPointer.Force(mac: try b.mac.me, sequence: try #require(sent.sequence)))

        let bundle = a.store.bundle(for: machine.id)
        #expect(try Self.openedState(in: bundle, of: machine.id, by: a.mac) == Self.blob)
        let snapshots = try await a.library.snapshots(of: try await a.machine("win"))
        #expect(snapshots.count > 2)
        for snapshot in snapshots {
            let opened = try Self.openedState(in: bundle, snapshot: snapshot, of: machine.id, by: a.mac)
            #expect(opened == Self.blob, "\(snapshot.origin)")
        }
    }

    // A park that begins while a start is between its gate and its run refuses before it writes anything (ADR-0260
    // point 12).
    @Test func aParkRacingAStartLeavesThePointerNamingTheMacThatRunsIt() async throws {
        let a = await place("Studio")
        let fake = try await RoamingMachineTests.store(a.mac)
        _ = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        await a.roaming.historiesEnded()
        let (held, start) = try await held(a, starting: "win")
        let ended = Mutex(false)

        let park = Task {
            // Counted as an answer, so the wait below looks again once the park ends.
            defer {
                ended.withLock { $0 = true }
                fake.answers.add()
            }
            return try await a.mac.park("win")
        }
        #expect(
            await fake.answers.until { _ in
                ended.withLock { $0 } || (try? RoamingMachineTests.pointer(fake, roamingID).sequence) == 3
            })
        held.release()

        _ = try await start.value
        let parked = await park.result
        #expect(throws: ServiceError.roaming(.shutDownToPark(machine: "win"))) { try parked.get() }
        #expect(try RoamingMachineTests.pointer(fake, roamingID).mac == (try a.mac.me))
        #expect(try await a.machine("win").roaming?.mac == (try a.mac.me))
    }

    // A checkpoint taken while a start is between its note and its run leaves the mark: the run changes the disks the
    // checkpoint's index describes (ADR-0260 point 18).
    @Test func aCheckpointRacingAStartKeepsTheMarkOfItsRun() async throws {
        let a = await place("Studio")
        _ = try await RoamingMachineTests.store(a.mac)
        let machine = try await windows("win", on: a)
        _ = try await a.mac.enable("win")
        await a.roaming.historiesEnded()
        let run = a.store.bundle(for: machine.id).roamingRun
        #expect(!FileManager.default.fileExists(atPath: run.path))
        let (held, start) = try await held(a, starting: "win")

        _ = try await a.mac.checkpoint("win")

        held.release()
        _ = try await start.value
        #expect(FileManager.default.fileExists(atPath: run.path))
    }

    // A move that fails before its commit takes away the bundle it made, so that no empty parked machine stays.
    // What another Mac left in the settings that name folders, devices and logins isn't this Mac's (ADR-0260 point 8
    // step 6).
    @Test func aMachineNewToThisMacBringsNoAccessToIt() async throws {
        let b = await place("Air")
        var sent = MachineConfiguration(
            name: "win", operatingSystem: .windows, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
            network: .nat(macAddress: MACAddress.randomLocallyAdministered()),
            display: DisplaySpec(width: 1600, height: 900), account: GuestAccount(user: "me"))
        sent.shares = [SharedFolder(name: "home", folder: URL(filePath: "/Users/me"))]
        sent.camera = CameraSettings(on: true, device: "Camera")
        sent.startsAtLogin = true
        sent.usbDevices = [USBDeviceKey(vendorID: 0x1050, productID: 0x0407)]
        let roaming = MachineRoaming(store: "store", roamingID: "machine", mac: nil)
        let manifest = RoamingManifest(
            roamingID: roaming.roamingID, epoch: 1, sequence: 1, previous: nil, chunkSize: Self.chunk, disks: [],
            files: [], oldestReader: "1", libtpmsProfile: nil, hardware: sent.hardware, madeAt: Date())
        let bundles = LibraryRoamingBundles(
            supervisor: b.supervisor, files: FileRoamingBundleFiles(store: b.store), libtpmsProfile: "default-v1")

        _ = try await bundles.receive(
            RoamingArrival(manifest: manifest, configuration: sent, name: nil, volume: nil, roaming: roaming),
            into: nil)

        let arrived = try await b.machine("win")
        #expect(arrived.id == sent.id && arrived.network == sent.network && arrived.roaming == roaming)
        #expect(arrived.shares.isEmpty && arrived.camera == nil && arrived.startsAtLogin == nil)
        #expect(arrived.usbDevices == nil)
    }

    @Test func aMoveThatFailsTakesAwayTheBundleItMade() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        let fake = try await RoamingMachineTests.store(a.mac, b.mac)
        _ = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        _ = try await a.mac.park("win")
        for key in RoamingMachineTests.objects(fake, "chunks") {
            fake.delete(at: key)
        }

        _ = await Self.problem { try await b.mac.moveHere(roamingID) }

        #expect(try await b.library.machines().isEmpty)
        #expect(try RoamingMachineTests.pointer(fake, roamingID).mac == nil, "parked again")
    }

    // The checkpoint is a roam job of the machine, which the library lists as one the person started (ADR-0260 point 9).
    @Test func aShutdownTakesACheckpointAndAForcedTurnOffNone() async throws {
        let a = await place("Studio")
        let fake = try await RoamingMachineTests.store(a.mac)
        let machine = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        await a.roaming.historiesEnded()
        let following = following(a)
        defer { following.cancel() }

        Self.state(.running, of: machine, on: a, 1)
        Self.state(.stopped, "Turned off by force.", of: machine, on: a, 2)
        Self.state(.running, of: machine, on: a, 3)
        Self.state(.stopped, of: machine, on: a, 4)

        #expect(await fake.answers.until { _ in (try? RoamingMachineTests.pointer(fake, roamingID).sequence) == 2 })
        #expect(try await a.library.snapshots(of: try await a.machine("win")).count == 2)
        let kinds = try await Self.events(of: "win", on: a) { $0 == .roamEnded(at: .thisMac) }
        #expect(kinds.contains { if case .roamStarted = $0 { true } else { false } })
        #expect(kinds.contains(.roamEnded(at: .thisMac)), "the checkpoint left it here")
        a.mac.settings.setCheckpointsAtShutdown(false)
        Self.state(.running, of: machine, on: a, 5)
        Self.state(.stopped, of: machine, on: a, 6)
        // Its look at the setting, off, decides that no checkpoint starts.
        #expect(await a.mac.settings.shutdownReads.until { $0 == 2 })
        #expect(try RoamingMachineTests.pointer(fake, roamingID).sequence == 2)
    }

    @Test func aCheckpointAtShutdownThatFailsIsTheMachinesEvent() async throws {
        let a = await place("Studio")
        let fake = try await RoamingMachineTests.store(a.mac)
        let machine = try await windows("win", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        await a.roaming.historiesEnded()
        let following = following(a)
        defer { following.cancel() }
        fake.failNext(
            Array(repeating: .status(403), count: 10), method: "GET", at: RoamingMachineTests.pointerKey(roamingID))

        Self.state(.running, of: machine, on: a, 1)
        Self.state(.stopped, of: machine, on: a, 2)

        let kinds = try await Self.events(of: "win", on: a) {
            if case .roamingCheckpointFailed = $0 { true } else { false }
        }
        let failure =
            kinds.lazy.compactMap { if case .roamingCheckpointFailed(let why) = $0 { why } else { nil } }.first
        #expect(failure?.code == "roaming", "\(String(describing: failure))")
    }

    // A read while it runs finds the forced move, and the machine's events tell the fork once (ADR-0260 point 11).
    @Test func aReadWhileItRunsTellsTheForkOnce() async throws {
        let a = await place("Studio")
        let b = await place("Air")
        _ = try await RoamingMachineTests.store(a.mac, b.mac)
        let machine = try await windows("win", on: a)
        let other = try await windows("dev", on: a)
        let roamingID = try await a.mac.enable("win").roamingID
        _ = try await a.mac.enable("dev")
        await a.roaming.historiesEnded()
        let following = following(a)
        defer { following.cancel() }
        let read = a.mac.clock.now.advanced(by: .seconds(15 * 60))
        Self.state(.running, of: machine, on: a, 1)
        #expect(await a.mac.clock.untilSleeper(dueAt: read))

        _ = try await b.mac.moveHere(roamingID, force: RoamingPointer.Force(mac: try a.mac.me, sequence: 1))
        a.mac.clock.advance(by: .seconds(15 * 60))

        let kinds = try await Self.events(of: "win", on: a) { $0 == .roamingMovedAway(to: "Air") }
        #expect(kinds.filter { $0 == .roamingMovedAway(to: "Air") }.count == 1)
        #expect(await a.roaming.kept(try await a.machine("win"))?.place == .fork)
        Self.state(.stopped, of: machine, on: a, 2)
        // Stops are taken in order: the fork's checkpoint would start before this one ends.
        Self.state(.running, of: other, on: a, 3)
        Self.state(.stopped, of: other, on: a, 4)
        _ = try await Self.events(of: "dev", on: a) { $0 == .roamEnded(at: .thisMac) }
        let after = try await a.supervisor.events(after: nil, of: "win", waiting: .zero).map(\.kind)
        #expect(!after.contains { if case .roamStarted = $0 { true } else { false } }, "no checkpoint of a fork")
    }

    @Test func historyKeepsTheNewestCheckpointsOfARealDisk() async throws {
        let a = await place("Studio", keptCheckpoints: 2)
        let fake = try await RoamingMachineTests.store(a.mac)
        let machine = try await windows("win", on: a)
        let bundle = a.store.bundle(for: machine.id)
        _ = try await a.mac.enable("win")
        for fill: UInt8 in [4, 5, 6] {
            await a.roaming.historiesEnded()
            try write(Data(repeating: fill, count: Self.chunk), to: bundle.rootDisk, at: 0)
            _ = try await a.mac.checkpoint("win")
        }
        await a.roaming.historiesEnded()

        #expect(RoamingMachineTests.objects(fake, "manifests").count == 2)
        #expect(RoamingMachineTests.objects(fake, "chunks").count == 3, "chunk 5 and the last two fills")
    }
}

// A library's files whose snapshot reads, once `isOn`, never return, as for an osmatesd that stopped there.
final class HangingFiles: RoamingBundleFiles {
    final class Switch: Sendable {
        private let on = Mutex(false)
        let reads = CountWatch()
        fileprivate let never = AsyncStream<Void>.makeStream()

        var isOn: Bool {
            get { on.withLock { $0 } }
            set { on.withLock { $0 = newValue } }
        }
    }

    private struct Opened: OpenedRoamingSnapshot {
        let opened: any OpenedRoamingSnapshot
        let hanging: Switch

        var disks: [RoamingDiskSize] { opened.disks }
        var files: [String: Data] { opened.files }

        func read(disk: String, at offset: UInt64, length: Int) async throws -> Data? {
            if hanging.isOn {
                hanging.reads.add()
                for await _ in hanging.never.stream {}
            }
            return try await opened.read(disk: disk, at: offset, length: length)
        }

        func close() async {
            await opened.close()
        }
    }

    private let files: FileRoamingBundleFiles
    private let hanging: Switch

    init(_ store: FileMachineStore, _ hanging: Switch) {
        files = FileRoamingBundleFiles(store: store)
        self.hanging = hanging
    }

    func open(_ snapshot: UUID, of machine: VirtualMachineID) async throws -> any OpenedRoamingSnapshot {
        Opened(opened: try await files.open(snapshot, of: machine), hanging: hanging)
    }

    func stage(_ snapshot: UUID, of machine: VirtualMachineID, disks: [RoamingDiskSize]) async throws
        -> any StagedRoamingSnapshot
    {
        try await files.stage(snapshot, of: machine, disks: disks)
    }

    func createBundle(_ configuration: MachineConfiguration, disks: [RoamingDiskSize], volume: String?) async throws {
        try await files.createBundle(configuration, disks: disks, volume: volume)
    }

    func index(of machine: VirtualMachineID) async throws -> RoamingIndex? {
        try await files.index(of: machine)
    }

    func setIndex(_ index: RoamingIndex?, of machine: VirtualMachineID) async throws {
        try await files.setIndex(index, of: machine)
    }

    func hasRun(_ machine: VirtualMachineID) async -> Bool {
        await files.hasRun(machine)
    }

    func setRun(_ ran: Bool, of machine: VirtualMachineID) async throws {
        try await files.setRun(ran, of: machine)
    }

    func synchronizeDisks(of machine: VirtualMachineID) async throws {
        try await files.synchronizeDisks(of: machine)
    }

    // None, so that each checkpoint reads the disks.
    func stamps(of machine: VirtualMachineID) async -> [RoamingDiskStamp]? {
        nil
    }

    func changes(of machine: VirtualMachineID) async -> DiskChanges? {
        nil
    }

    func removeChanges(of machine: VirtualMachineID) async throws {
        try await files.removeChanges(of: machine)
    }
}
