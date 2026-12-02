import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import OSMatesPresentation
import OSMatesTesting
import Testing

// Offline machines, Move to… and Show in Finder, and the creator's volume (ADR-0159).
@Suite struct MachineVolumeActionsTests {
    static let drive = MachineVolume(
        id: "7A1B2C3D-0000-4000-8000-0000000000E7", name: "Samsung T7", canLeaveTheMac: true)

    @Test func anOfflineMachineDoesNothingButShowWhatAgentsDid() {
        let condition = MachineCondition(phase: .offline, origin: .library, volume: "Samsung T7")
        let actions = MachineActions(condition)

        for action in MachineAction.allCases where action != .showActivity && action != .showRecordings {
            #expect(actions.refusal(of: action) == .phase(.offline), "\(action)")
        }
        #expect(actions.allows(.showActivity) && actions.allows(.showRecordings))
        #expect(MachineStatus(condition).phase == .offline(volume: "Samsung T7"))
        #expect(actions.items(in: .libraryContextMenu).isEmpty)
    }

    @Test func aShutDownLibraryMachineMoves() {
        for phase in [MachineCondition.Phase.stopped, .failed] {
            #expect(MachineActions(MachineCondition(phase: phase, origin: .library)).allows(.moveToVolume))
        }
        for phase in [MachineCondition.Phase.running, .paused, .starting, .stopping, .suspended] {
            #expect(
                MachineActions(MachineCondition(phase: phase, origin: .library, hasWorker: true)).refusal(
                    of: .moveToVolume) == .phase(phase))
        }
        #expect(!MachineActions(MachineCondition(phase: .stopped, origin: .temporary)).allows(.moveToVolume))
        #expect(!MachineActions(MachineCondition(phase: .stopped, origin: .specFile)).allows(.moveToVolume))
        #expect(
            MachineActions(MachineCondition(phase: .stopped, origin: .library, isCompacting: true)).refusal(
                of: .moveToVolume) == .compacting)
    }

    @Test func aMoveHoldsTheMachine() {
        let actions = MachineActions(MachineCondition(phase: .stopped, origin: .library, isMoving: true))

        for action in [MachineAction.start, .delete, .moveToVolume, .compactDisk] {
            #expect(actions.refusal(of: action) == .moving, "\(action)")
        }
    }

    @Test func showInFinderIsForABundle() {
        #expect(
            MachineActions(MachineCondition(phase: .running, origin: .library, hasWorker: true)).allows(.showInFinder))
        #expect(MachineActions(MachineCondition(phase: .stopped, origin: .temporary)).allows(.showInFinder))
        #expect(!MachineActions(MachineCondition(phase: .running, origin: .specFile)).allows(.showInFinder))
        #expect(
            !MachineActions(MachineCondition(phase: .creating(.preparing), origin: .installation)).allows(.showInFinder)
        )
    }

    @Test func theMenusOfferBoth() {
        let actions = MachineActions(MachineCondition(phase: .stopped, origin: .library))

        for placement in [ActionPlacement.libraryContextMenu, .machineMenu] {
            let offered = actions.items(in: placement).joined().filter(\.isEnabled).map(\.action)
            #expect(offered.contains(.showInFinder) && offered.contains(.moveToVolume), "\(placement)")
        }
    }

    @Test func theListingsOfflineMachineIsAnOfflineEntry() throws {
        let configuration = MachineConfiguration(
            name: "dev", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
            network: .nat(macAddress: MACAddress("02:05:a7:de:00:01")!), account: GuestAccount(user: "me"))
        let listing = LibraryListing(machines: [
            ListedMachine(
                status: VirtualMachineStatus(id: configuration.id, name: "dev", state: .offline),
                configuration: configuration, volume: "Samsung T7", volumeID: Self.drive.id),
            ListedMachine(
                status: VirtualMachineStatus(id: VirtualMachineID(), name: "web", state: .stopped),
                configuration: MachineConfiguration(
                    name: "web", cpuCount: 2, memorySize: 2 << 30, diskSize: 8 << 30,
                    network: .nat(macAddress: MACAddress("02:05:a7:de:00:02")!), account: GuestAccount(user: "me")),
                bundle: "/Users/me/Library/Application Support/OSMates/Machines/web.osmate"),
        ])

        let entries = LibraryEntry.items(from: listing, templates: [])

        let offline = try #require(entries.first { $0.name == "dev" })
        #expect(offline.isOffline && offline.volume == "Samsung T7" && offline.isInLibrary && !offline.canStart)
        #expect(offline.volumeID == Self.drive.id)
        let web = try #require(entries.first { $0.name == "web" })
        #expect(web.bundle?.lastPathComponent == "web.osmate" && web.canMove && web.canShowInFinder)
    }

    // Two drives can share a name; only the UUID tells them apart.
    @Test func aNameTwoAttachedVolumesHaveIsRefused() throws {
        let twin = MachineVolume(id: "11111111-0000-4000-8000-000000000000", name: "Samsung T7")
        let away = MachineVolume(
            id: "22222222-0000-4000-8000-000000000000", name: "Backup", isAttached: false, refusal: .notAttached)
        let backup = MachineVolume(id: "33333333-0000-4000-8000-000000000000", name: "Backup")
        let volumes = [Self.drive, twin, away, backup]

        #expect(throws: VolumeProblem.sameName("Samsung T7")) { try MachineVolume.named("Samsung T7", in: volumes) }
        #expect(try MachineVolume.named(twin.id.lowercased(), in: volumes) == twin)
        #expect(try MachineVolume.named("Backup", in: volumes) == backup, "the attached one")
        #expect(throws: VolumeProblem.noSuchVolume("Data")) { try MachineVolume.named("Data", in: volumes) }
    }
}

// The creator's Volume picker reaches the request and the estimate (ADR-0159).
extension MachineCreatorModelTests {
    @Test func takesTheVolumeChosenForTheMachine() async throws {
        await store.addVolume(MachineVolumeActionsTests.drive)
        let model = try await makeModel()
        await model.load()
        try choose("debian-13", in: model)
        model.name = "dev"

        #expect(model.volumes.map(\.name) == ["Macintosh HD", "Samsung T7"])
        #expect(model.chosenVolume?.isStartup == true && model.request?.volume == nil)

        model.volume = MachineVolumeActionsTests.drive.id

        #expect(model.request?.volume == MachineVolumeActionsTests.drive.id)
        try await eventually(timeout: .seconds(3)) { model.estimate?.volumeName == "Samsung T7" }
    }

    @Test func aMacOSMachineOnADriveSaysWhatICloudDoes() async throws {
        await store.addVolume(MachineVolumeActionsTests.drive)
        let model = try await makeModel()
        await model.load()
        try choose("macos", in: model)
        model.name = "mac"
        #expect(model.volumeNote == nil)

        model.volume = MachineVolumeActionsTests.drive.id

        #expect(
            model.volumeNote
                == "If mac starts on another Mac, it gets a new identity there, and iCloud in it asks you to sign in again."
        )
    }
}
