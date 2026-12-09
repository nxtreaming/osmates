import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesTesting
import Testing

// macOS 27 opens no web page with fewer than 4 CPUs. OSMates starts every macOS machine at its template's 4 and keeps
// the fewer a person gives, through settings, clones and starts, without refusing or raising them.
extension MachineLibraryTests {
    @Test func aMacOSCreationTakesTheCPUsItIsAsked() async throws {
        var defaults = MachineRequest(template: .macOS, name: "mac")
        defaults.password = "secret"
        let (machine, install) = try await stageMacOS(defaults)
        #expect(machine.cpuCount == 4 && install.cpuCount == 4)

        var fewer = MachineRequest(template: .macOS, name: "small", cpuCount: 2)
        fewer.password = "secret"
        let (small, _) = try await stageMacOS(fewer)
        #expect(small.cpuCount == 2)
    }

    // A machine an older version left at 3, or one its person set to 2, keeps that count as it is.
    @Test func aMacOSMachineKeepsItsCPUsThroughSettingsClonesAndStarts() async throws {
        let (staged, _) = try await stageMacOS(macOSRequest())
        try await library.commitStaged(staged)
        var older = staged
        older.cpuCount = 3
        try await store.update(older)
        let loaded = try await library.machine(named: "mac")
        #expect(loaded.cpuCount == 3)
        try library.checkLimits(of: loaded)

        let set = try await library.record(.cpuCount(2), for: loaded)
        let kept = try await stored(set)
        #expect(set.cpuCount == 2 && kept.cpuCount == 2)
        try library.checkLimits(of: set)

        let snapshot = SnapshotRecord(name: "before", includesMemory: false, hardware: set.hardware)
        let clone = try await library.clone(
            set, files: nil, snapshot: nil, as: "mac-copy", isEphemeral: false, owner: nil)
        let run = try await library.clone(set, files: nil, snapshot: nil, as: "mac-run", isEphemeral: true, owner: nil)
        let atSnapshot = try await library.clone(
            set, files: nil, snapshot: snapshot, as: "mac-before", isEphemeral: false, owner: nil)
        for copy in [clone, run, atSnapshot] {
            #expect(copy.cpuCount == 2, "\(copy.name)")
            try library.checkLimits(of: copy)
        }
    }
}
