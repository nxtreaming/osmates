import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Creations run only as jobs, whose progress is the creation's step (ADR-0047).
@Suite(.timeLimit(.minutes(1))) struct JobQueueCreationTests {
    let launcher = FakeWorkerLauncher()
    let store = FakeMachineStore()
    let images = FakeImageProvider()
    let secrets = FakeSecretStore()
    let control = FakeMachineControl()
    let supervisor: VirtualMachineSupervisor
    let jobs: JobQueue

    init() {
        supervisor = VirtualMachineSupervisor(
            networks: FakeNetworkProvider(), launcher: launcher,
            library: .fake(store: store, images: images, secrets: secrets), hostNetwork: FakeHostNetwork(),
            processes: FakeProcessMonitor(),
            processIdentifier: 1, version: "1",
            timing: VirtualMachineSupervisor.Timing(
                rejoinGrace: .seconds(10), workerExit: .milliseconds(200), powerOffTimeout: .milliseconds(100),
                forceQuitTimeout: .milliseconds(100)))
        jobs = JobQueue(
            service: supervisor, output: FakeJobOutputStore(), host: FakeHostFileSystem())
    }

    let linux = MachineRequest(name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
    let windows = MachineRequest(
        name: "win", image: WindowsInstallation.catalogID, cpuCount: 4, memorySize: 8 << 30, diskSize: 64 << 30,
        installationFileName: "Win11_Arm64.iso", password: "secret")

    func media() throws -> HandedFile {
        try FakeHandedFiles.make(Data("ISO".utf8), named: "Win11_Arm64.iso")
    }

    func until(_ condition: () async throws -> Bool) async throws {
        for _ in 0..<300 where !(try await condition()) {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(try await condition())
    }

    func progress(of job: JobStatus) async throws -> JobProgress? {
        try await jobs.job(job.id, waiting: .zero).progress
    }

    @Test func createJobReportsDownloadBytes() async throws {
        await images.holdRequests()
        let job = try await jobs.startJob(.createMachine(linux))

        try await until { try await progress(of: job)?.step == .downloading(received: 0, total: 100) }
        #expect(try await progress(of: job)?.fraction == 0)
        #expect(try await progress(of: job)?.message == "Downloading 0 of 0 MiB")
        #expect(
            try await supervisor.creations().first?.state
                == .inProgress(
                    step: .downloading(received: 0, total: 100), job: job.id))

        await images.release()
        let status = try await jobs.job(job.id, waiting: .seconds(10))
        #expect(status.state == .succeeded)
        guard case .machine(let machine) = status.result else {
            Issue.record("expected a machine")
            return
        }
        #expect(machine.name == "dev")
    }

    @Test func cancellingACreateJobCancelsTheDownload() async throws {
        await images.holdRequests()
        let job = try await jobs.startJob(.createMachine(linux))
        try await until { try await !supervisor.creations().isEmpty }

        try await jobs.cancelJob(job.id)

        #expect(try await jobs.job(job.id, waiting: .seconds(10)).state == .cancelled)
        #expect(await images.cancelledDownloads == 1)
        #expect(try await supervisor.creations().isEmpty, "a cancelled creation goes, and frees its name")
    }

    @Test func createJobCarriesTheHandedFile() async throws {
        let job = try await jobs.startJob(.createMachine(windows), media: try media())
        let id = try await launchedWorker()

        #expect(await store.received[store.stagingBundle(for: id).installationMedia] == Data("ISO".utf8))
        try await jobs.cancelJob(job.id)
        #expect(try await jobs.job(job.id, waiting: .seconds(10)).state == .cancelled)
    }

    @Test func refusesAFileForAnotherJob() async throws {
        await #expect(throws: ServiceError.self) {
            try await jobs.startJob(
                .startMachine(name: "dev", readiness: .running, options: StartOptions()), media: try media())
        }
    }

    @Test func jobProgressFollowsTheCreationsStep() async throws {
        let job = try await jobs.startJob(.createMachine(windows), media: try media())
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)

        try await until { try await progress(of: job)?.step == .installingWindows }
        #expect(try await progress(of: job)?.fraction == nil)
        try await jobs.cancelJob(job.id)
        _ = try await jobs.job(job.id, waiting: .seconds(10))
    }

    // `vm create` and `vm_create`, which follow the job, say why the installation stands still (ADR-0046).
    @Test func jobProgressShowsThePauseOfAnInstallation() async throws {
        let fullVolume = "the volume holding /m/disk.img is full; the machine continues once there is room"
        let job = try await jobs.startJob(.createMachine(windows), media: try media())
        let id = try await launchedWorker()
        _ = try await supervisor.checkIn(id, worker: 9, control: control)
        try await supervisor.report(.running, detail: nil, for: id)
        try await until { try await progress(of: job)?.step == .installingWindows }

        try await supervisor.report(.paused, detail: fullVolume, for: id)

        try await until {
            try await progress(of: job)?.message.description == "Installing Windows, paused: \(fullVolume)"
        }
        #expect(try await progress(of: job)?.step == .installingWindows)
        try await supervisor.report(.running, detail: nil, for: id)
        try await until { try await progress(of: job)?.message == "Installing Windows" }
        try await jobs.cancelJob(job.id)
        _ = try await jobs.job(job.id, waiting: .seconds(10))
    }

    static let burst: [CreationStep] = [
        .downloading(received: 0, total: 100), .downloading(received: 40, total: 100),
        .downloading(received: 100, total: 100), .verifying, .unpacking,
    ]

    // The image reports its steps at once, and the creation finishes right after the last: the supervisor hands the job
    // each one, in order.
    @Test func theSupervisorHandsEveryStepToTheJobInOrder() async throws {
        await images.setSteps(Self.burst)
        let heard = Locked<[JobProgress]>([])

        _ = try await supervisor.createMachine(linux, job: JobID()) { progress in heard.withLock { $0.append(progress) }
        }

        #expect(heard.value.map(\.step) == ([.preparing] + Self.burst + [.finishing]).map(Optional.some))
        #expect(heard.value.last == JobProgress(.finishing))
    }

    // Steps that come faster than a second apart, the last right before the creation ends: the job's progress is the
    // last one when the job ends, which a follower's final read prints, and the job keeps each of them.
    @Test func theLastStepStaysTheJobsProgressUntilItEnds() async throws {
        await images.setSteps(Self.burst)

        let job = try await jobs.startJob(.createMachine(linux))
        let status = try await jobs.job(job.id, waiting: .seconds(10))

        #expect(status.state == .succeeded)
        #expect(status.progress?.step == .finishing, "\(String(describing: status.progress))")
        #expect(
            status.creationSteps == [
                .preparing, .downloading(received: 100, total: 100), .verifying, .unpacking, .finishing,
            ])
    }

    // A step the creation stays at is the job's progress and its last step until the next comes.
    @Test func aHeldStepIsTheJobsProgress() async throws {
        await images.setSteps(Self.burst)
        await images.holdRequests()

        let job = try await jobs.startJob(.createMachine(linux))
        try await until { try await progress(of: job)?.step == Self.burst[0] }

        #expect(try await jobs.job(job.id, waiting: .zero).creationSteps == [.preparing, Self.burst[0]])
        await images.release()
        #expect(try await jobs.job(job.id, waiting: .seconds(10)).progress?.step == .finishing)
    }

    @Test func resumeCreationFinishesAnInterruptedCreation() async throws {
        let recorded = MachineCreation(request: linux)
        await store.record(recorded)

        let job = try await jobs.startJob(.resumeCreation("dev"))
        let status = try await jobs.job(job.id, waiting: .seconds(10))

        #expect(status.state == .succeeded && status.kind == .resumeCreation)
        #expect(await store.configurations[recorded.id]?.name == "dev")
        #expect(try await supervisor.creations().isEmpty)
    }

    @Test func resumeCreationTakesTheHandedFile() async throws {
        let recorded = MachineCreation(
            request: windows, phase: .copy,
            installationFile: InstallationFileRecord(name: "Win11_Arm64.iso", size: 3),
            windowsSetup: WindowsSetup.pinned(in: WindowsMediaSamples.microsoft26300))
        await store.record(recorded)
        try secrets.store("secret", for: recorded.id.description)

        let refused = try await jobs.startJob(.resumeCreation("win"))
        #expect(
            try await jobs.job(refused.id, waiting: .seconds(10)).failure
                == ServiceFailure(
                    explanation: ServiceError.installationFileNeeded(
                        file: "Win11_Arm64.iso", creation: "win", kind: .iso
                    )
                    .explanation))

        let job = try await jobs.startJob(.resumeCreation("win"), media: try media())
        _ = try await launchedWorker()
        #expect(await store.received[store.stagingBundle(for: recorded.id).installationMedia] == Data("ISO".utf8))
        try await jobs.cancelJob(job.id)
        _ = try await jobs.job(job.id, waiting: .seconds(10))
    }

    @Test func resumeCreationsStartsAJobForEachResumableCreation() async throws {
        await store.record(MachineCreation(request: linux))
        var second = linux
        second.name = "web"
        await store.record(MachineCreation(request: second))
        await supervisor.resume()

        await jobs.resumeCreations()

        let started = try await jobs.jobs()
        #expect(Set(started.map(\.machine)) == ["dev", "web"])
        #expect(started.allSatisfy { $0.kind == .resumeCreation })
        for job in started {
            #expect(try await jobs.job(job.id, waiting: .seconds(10)).state == .succeeded)
        }
    }

    func launchedWorker() async throws -> VirtualMachineID {
        for _ in 0..<300 where launcher.launched.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        return try #require(launcher.launched.last)
    }
}
