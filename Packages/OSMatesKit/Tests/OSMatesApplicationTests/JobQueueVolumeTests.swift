import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesTesting
import Testing

// Machines on other volumes: offline while their volume is away, and moved as a job (ADR-0159).
extension JobQueueTests {
    static let drive = MachineVolume(
        id: "7A1B2C3D-0000-4000-8000-0000000000E7", name: "Samsung T7", canLeaveTheMac: true)

    func onTheDrive(_ name: String = "dev") async throws -> MachineConfiguration {
        await store.addVolume(Self.drive)
        let machine = try await stoppedMachine(name)
        await store.place(machine.id, onVolume: Self.drive.id)
        return machine
    }

    @Test func listsAMachineWhoseVolumeWentAsOffline() async throws {
        let machine = try await onTheDrive()

        await store.detach(Self.drive.id)

        let listing = try await supervisor.library(includingSpace: false)
        let listed = try #require(listing.machines.first { $0.id == machine.id })
        #expect(listed.status.state == .offline)
        #expect(listed.volume == "Samsung T7" && listed.configuration?.name == "dev" && listed.bundle == nil)
        #expect(listing.volumes.first { $0.id == Self.drive.id }?.isAttached == false)
        let info = try await supervisor.info(of: "dev")
        #expect(info.status.state == .offline && info.volume == "Samsung T7")
    }

    @Test func refusesEveryOperationOnAnOfflineMachine() async throws {
        _ = try await onTheDrive()
        await store.detach(Self.drive.id)
        let offline = ServiceError.machineOffline(machine: "dev", volume: "Samsung T7")

        await #expect(throws: offline) { _ = try await supervisor.startMachine(named: "dev") }
        await #expect(throws: offline) {
            _ = try await supervisor.createSnapshot(of: "dev", named: nil, includingMemory: false)
        }
        await #expect(throws: offline) {
            _ = try await supervisor.clone(CloneRequest(source: "dev", name: "copy"))
        }
        await #expect(throws: offline) { try await supervisor.deleteMachine(named: "dev") }
        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Macintosh HD")))
        #expect(try await finished(job).failure?.description == offline.description)
        #expect(offline.explanation.kind == .temporary)
    }

    @Test func anOfflineMachineKeepsItsName() async throws {
        _ = try await onTheDrive()
        await store.detach(Self.drive.id)

        await #expect(throws: ServiceError.machineExists("dev")) {
            _ = try await stoppedMachine("dev")
        }
    }

    @Test func aMachineComesBackWithItsVolume() async throws {
        let machine = try await onTheDrive()
        await store.detach(Self.drive.id)

        await store.attach(Self.drive.id)

        let listed = try await supervisor.library(includingSpace: false).machines.first { $0.id == machine.id }
        #expect(listed?.status.state == .stopped && listed?.volume == "Samsung T7")
        _ = try await supervisor.startMachine(named: "dev")
    }

    @Test func movesAMachineAsAJob() async throws {
        let machine = try await stoppedMachine()
        await store.addVolume(Self.drive)
        await store.holdMoves()

        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Samsung T7")))
        #expect(job.kind == .moveMachine && job.summary == "Move dev to Samsung T7" && job.machine == "dev")
        try await eventually { await store.waitingMoves == 1 }
        try await eventually { try await jobs.job(job.id, waiting: .zero).progress?.fraction == 0.25 }
        await #expect(throws: ServiceError.machineBeingMoved("dev", job: job.id)) {
            _ = try await supervisor.startMachine(named: "dev")
        }
        await store.releaseMoves()

        let finished = try await finished(job)
        #expect(finished.state == .succeeded)
        #expect(
            finished.result
                == .moved(
                    MachineMoveResult(machine: "dev", from: "Macintosh HD", to: "Samsung T7", copiedBytes: 8 << 30)))
        #expect(await store.moves.map(\.machine) == [machine.id])
        #expect(await store.volume(of: machine.id)?.id == Self.drive.id)
        let events = try await supervisor.events(after: nil, of: "dev", waiting: .zero).map(\.kind)
        #expect(events.contains(.moveStarted(job: job.id)) && events.contains(.moveEnded(to: "Samsung T7")))
        _ = try await supervisor.startMachine(named: "dev")
    }

    // ADR-0132 point 6, for a macOS machine installed from macOS 15 or later on a volume that can leave the Mac.
    @Test func aMacOSMachineMovedToADriveSaysWhatICloudDoes() async throws {
        let machine = try await stoppedMachine()
        var macOS = machine
        macOS.operatingSystem = .macOS
        macOS.source = ImageSource(image: RestoreImage.catalogID, version: "27.0.1")
        try await store.update(macOS)
        await store.addVolume(Self.drive)

        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: Self.drive.id)))

        guard case .moved(let result) = try await finished(job).result else {
            Issue.record("no result")
            return
        }
        #expect(
            result.note
                == "If dev starts on another Mac, it gets a new identity there, and iCloud in it asks you to sign in again."
        )
        #expect(MacICloud.moveNote(macOS, to: MachineVolume(id: "internal", name: "VMs")) == nil)
    }

    @Test func refusesAMoveOfARunningMachine() async throws {
        _ = try await runningMachine()
        await store.addVolume(Self.drive)

        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Samsung T7")))

        let failed = try await finished(job)
        #expect(failed.failure?.description == ServiceError.volumeRefused(.running(machine: "dev")).description)
        #expect(await store.moves.isEmpty)
    }

    @Test func refusesAMoveToTheVolumeItIsOn() async throws {
        _ = try await onTheDrive()

        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Samsung T7")))

        #expect(
            try await finished(job).failure?.description
                == ServiceError.volumeRefused(.sameVolume(machine: "dev", volume: "Samsung T7")).description)
    }

    @Test func refusesAVolumeNoMachineCanGoOn() async throws {
        _ = try await stoppedMachine()
        await store.addVolume(
            MachineVolume(
                id: "22222222-0000-4000-8000-000000000000", name: "USB Stick", format: "exfat", refusal: .notAPFS))

        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "USB Stick")))

        #expect(
            try await finished(job).failure?.description
                == ServiceError.volumeRefused(.volume(.notAPFS, volume: "USB Stick", format: "exfat")).description)
        let unknown = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Backup")))
        #expect(
            try await finished(unknown).failure?.description
                == ServiceError.volumeRefused(.noSuchVolume("Backup")).description)
    }

    @Test func refusesAMoveTheVolumeHasNoRoomFor() async throws {
        _ = try await stoppedMachine()
        await store.addVolume(Self.drive, space: LibraryVolume(name: "Samsung T7", available: 4 << 30, free: 4 << 30))

        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Samsung T7")))

        #expect(
            try await finished(job).failure?.description
                == ServiceError.insufficientSpace(
                    needed: 8 << 30, available: 4 << 30, volume: "Samsung T7", purpose: .move
                ).description)
        #expect(await store.moves.isEmpty)
    }

    // A move cut halfway, by a cancel or a failure, leaves the machine where it was, free for the next operation.
    @Test func aCancelledMoveLeavesTheMachineWhereItWas() async throws {
        let machine = try await stoppedMachine()
        await store.addVolume(Self.drive)
        await store.holdMoves()
        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Samsung T7")))
        try await eventually { await store.waitingMoves == 1 }

        try await jobs.cancelJob(job.id)

        #expect(try await finished(job).state == .cancelled)
        #expect(await store.volume(of: machine.id)?.isStartup == true)
        _ = try await supervisor.startMachine(named: "dev")
    }

    @Test func aMoveThatFailsHalfwayLeavesTheMachineWhereItWas() async throws {
        let machine = try await stoppedMachine()
        await store.addVolume(Self.drive)
        await store.setMoveFailure(VolumeFilled(volume: "Samsung T7"))

        let job = try await jobs.startJob(.moveMachine(MachineMoveRequest(machine: "dev", volume: "Samsung T7")))

        let failed = try await finished(job)
        #expect(
            failed.failure?.description
                == ServiceError.volumeFilled(volume: "Samsung T7", purpose: .move, creation: nil, file: nil)
                .description)
        #expect(await store.volume(of: machine.id)?.isStartup == true)
        _ = try await supervisor.startMachine(named: "dev")
    }

    @Test func createsAMachineOnTheVolumeItsRequestNames() async throws {
        await store.addVolume(Self.drive)
        var request = MachineRequest(
            name: "dev", image: "debian-13", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30)
        request.volume = "Samsung T7"

        let machine = try await supervisor.createMachine(request)

        #expect(await store.volume(of: machine.id)?.id == Self.drive.id)
        request.name = "stick"
        request.volume = "USB Stick"
        await #expect(throws: ServiceError.volumeRefused(.noSuchVolume("USB Stick"))) {
            _ = try await supervisor.createMachine(request)
        }
    }

}

// A creation on another volume: the image cache on the startup volume takes the download, the machine's volume the
// system and a copy of the unpacked image (ADR-0159).
extension MachineLibraryTests {
    static let drive = MachineVolume(id: "7A1B2C3D-0000-4000-8000-0000000000E7", name: "Samsung T7")

    @Test func countsADownloadAgainstTheCachesVolume() async throws {
        let template = MachineTemplate.macOS
        await store.addVolume(
            Self.drive, space: LibraryVolume(name: "Samsung T7", available: 40 << 30, free: 40 << 30))
        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 10 << 30, free: 10 << 30))
        var request = macOSRequest()
        request.volume = "Samsung T7"

        let estimate = try await library.estimate(
            template: template.id, diskSize: 64 << 30, file: nil, volume: "Samsung T7")
        #expect(estimate.volumeName == "Samsung T7" && estimate.needed == template.installedSize)
        await #expect(
            throws: ServiceError.insufficientSpace(
                needed: template.downloadSize, available: 10 << 30, volume: "Macintosh HD", purpose: .creation)
        ) {
            try await library.beginCreation(request, file: nil)
        }

        await store.setVolume(LibraryVolume(name: "Macintosh HD", available: 30 << 30, free: 30 << 30))
        _ = try await library.beginCreation(request, file: nil)
    }

    @Test func aCachedImageIsCopiedOntoAnotherVolume() async throws {
        let template = try #require(MachineTemplate.named("debian-13"))
        await store.addVolume(Self.drive)
        await images.cache(template.image)

        let estimate = try await library.estimate(
            template: template.id, diskSize: 32 << 30, file: nil, volume: "Samsung T7")
        let startup = try await library.estimate(template: template.id, diskSize: 32 << 30, file: nil)

        #expect(estimate.needed == template.installedSize + template.unpackedSize)
        #expect(startup.needed == template.installedSize, "a clone in the cache's volume")
    }
}

// An agent sees which volume a machine is on, never where its bundle is on the Mac (ADR-0159).
extension AgentGateTests {
    @Test func anAgentLearnsNoBundlePath() async throws {
        let machine = try await world.machine()
        try await world.grant([.observe], on: .machine("dev"))
        let gate = world.gate(try await world.session())

        let info = try await gate.info(of: "dev")
        let listing = try await gate.library(includingSpace: false)

        #expect(info.bundle == nil && info.volume != nil)
        #expect(listing.machines.first { $0.id == machine.id }.map { $0.bundle == nil } == true)
        #expect(try await world.supervisor.info(of: "dev").bundle != nil, "the person's has it")
    }
}
