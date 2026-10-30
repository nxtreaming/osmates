import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// Bundles stay out of backups until the person turns them on, which includes every bundle (ADR-0124 points 6 and 7).
extension MachineLibraryTests {
    @Test func stagesNewBundlesOutOfBackupsByDefault() async throws {
        let machine = try await create(request())

        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)

        #expect(await store.stagedOutOfBackups[machine.id] == true)
        #expect(await store.stagedOutOfBackups[clone.id] == true)
        #expect(!library.backsUpMachines)
    }

    @Test func stagesNewBundlesPlainOnceBackupsAreOn() async throws {
        try await library.setMachineBackups(included: true)

        let machine = try await create(request())
        let clone = try await library.clone(
            machine, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)

        #expect(await store.stagedOutOfBackups[machine.id] == false)
        #expect(await store.stagedOutOfBackups[clone.id] == false)
        #expect(library.backsUpMachines)
    }

    // With backups on, an exclusion the person set on one bundle stays.
    @Test func appliesTheExclusionAtStartOnlyWhileOff() async throws {
        try await library.applyBackupSettingAtStart()
        #expect(await store.backupSwitches == [true])

        settings.setBacksUpMachines(true)
        try await library.applyBackupSettingAtStart()
        #expect(await store.backupSwitches == [true], "nothing changes while backups are on")

        settings.setBacksUpMachines(false)
        await store.failBackupSwitches(with: TestFailure())
        await #expect(throws: ServiceError.self) { try await library.applyBackupSettingAtStart() }
    }

    @Test func switchingOnIncludesEveryBundle() async throws {
        try await library.setMachineBackups(included: true)
        try await library.setMachineBackups(included: false)

        #expect(await store.backupSwitches == [false, true])
        #expect(settings.changes == [true, false], "recorded before the bundles change")
    }

    // The setting is recorded even when a bundle cannot change; the next switch tries again, a start only while
    // backups are off.
    @Test func aSwitchThatFailsSaysSo() async throws {
        await store.failBackupSwitches(with: TestFailure())

        await #expect(throws: ServiceError.self) { try await library.setMachineBackups(included: true) }
        #expect(library.backsUpMachines)
    }

    // A bundle staged under the setting before a switch is in the switch's walk.
    @Test func aSwitchWaitsForAStagingBundleUnderWay() async throws {
        let machine = try await create(request())
        await store.holdClones()
        let library = library
        let cloning = Task {
            try await library.clone(machine, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        }
        try await eventually { await store.heldCloneCount == 1 }
        let switching = Task { try await library.setMachineBackups(included: true) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(settings.changes.isEmpty)

        await store.releaseClones()
        let clone = try await cloning.value
        try await switching.value

        #expect(
            await store.backupEvents.suffix(2) == [
                .staged(clone.id, outOfBackups: true), .switched(outOfBackups: false),
            ])
    }

    // A staging bundle, and the next switch, wait for the switch under way.
    @Test func stagingAndTheNextSwitchWaitForTheSwitchUnderWay() async throws {
        let machine = try await create(request())
        await store.holdBackupSwitches()
        let library = library
        let including = Task { try await library.setMachineBackups(included: true) }
        try await eventually { await store.heldBackupSwitchCount == 1 }
        let excluding = Task { try await library.setMachineBackups(included: false) }
        let cloning = Task {
            try await library.clone(machine, files: nil, snapshot: nil, as: "copy", isEphemeral: false, owner: nil)
        }
        try await Task.sleep(for: .milliseconds(50))
        #expect(settings.changes == [true])
        #expect(await store.heldBackupSwitchCount == 1)
        #expect(await store.clones.isEmpty)

        await store.releaseBackupSwitches()
        try await including.value
        try await excluding.value
        let clone = try await cloning.value

        #expect(settings.changes == [true, false])
        #expect(await store.backupSwitches == [false, true])
        #expect(await store.stagedOutOfBackups[clone.id] == true)
    }

    func eventually(_ condition: () async -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(30)
        while !(await condition()), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        #expect(await condition())
    }
}
