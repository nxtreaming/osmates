import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesLaunchers
import Testing

// What osmatesd does with the apps a worker reports, the icons it sends and the machine's name, deletion and setting
// (ADR-0249 point 12).
@Suite(.timeLimit(.minutes(1))) struct LaunchersTests {
    let machine = LauncherMachine(
        id: VirtualMachineID(UUID(uuidString: "6F1C2B4E-0000-4000-8000-0000000000B2")!), name: "win 11",
        bundle: URL(filePath: "/library/win.osmate"), launchersOn: true)
    let notepad = TestApp("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", name: "Notepad", shade: 0x40)
    let paint = TestApp("Microsoft.Paint_8wekyb3d8bbwe!App", name: "Paint", shade: 0x80)
    let files = FakeLauncherFiles()

    func launchers(build: String = "b1", machines: FakeLauncherMachines? = nil) -> (Launchers, FakeLauncherMachines) {
        let machines = machines ?? FakeLauncherMachines([machine])
        return (Launchers(files: files, machines: machines, build: build), machines)
    }

    func index() -> LauncherIndex? {
        files.index(in: machine.bundle)
    }

    @Test func asksForTheIconsItLacksAndWritesTheRestAtOnce() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, _) = launchers()
        let answer = try await launchers.launcherApps([notepad.app, paint.app], digest: "d1", of: machine.id)
        #expect(answer.wanted == [paint.app.icon])
        #expect(answer.launchers == [notepad.app.id])
        #expect(files.files(in: "win 11") == ["Notepad"])
        #expect(index()?.folder == "win 11")
        #expect(index()?.launchers.map(\.build) == ["b1"])
    }

    @Test func writesTheOthersOnceTheirIconsCame() async throws {
        let (launchers, _) = launchers()
        let answer = try await launchers.launcherApps([notepad.app, paint.app], digest: "d1", of: machine.id)
        #expect(answer.wanted == [notepad.app.icon, paint.app.icon] && answer.launchers.isEmpty)
        try await launchers.launcherIcon(notepad.app.icon, pixels: notepad.pixels, of: machine.id)
        #expect(files.writes.isEmpty, "it waits for every icon the list asked for")
        try await launchers.launcherIcon(paint.app.icon, pixels: paint.pixels, of: machine.id)
        #expect(files.files(in: "win 11") == ["Notepad", "Paint"])
        #expect(files.writes.map(\.pixels) == [notepad.pixels, paint.pixels])
        let again = try await launchers.launcherApps([notepad.app, paint.app], digest: "d1", of: machine.id)
        #expect(again.wanted.isEmpty && again.launchers == [notepad.app.id, paint.app.id])
        #expect(files.writes.count == 2, "nothing changed, so nothing is written again")
    }

    @Test func takesOnlyPixelsOfTheSizeAndHashItAskedFor() async throws {
        let (launchers, _) = launchers()
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        await #expect(throws: ServiceError.self) {
            try await launchers.launcherIcon(notepad.app.icon, pixels: notepad.pixels.dropLast(4), of: machine.id)
        }
        await #expect(throws: ServiceError.self) {
            try await launchers.launcherIcon(notepad.app.icon, pixels: paint.pixels, of: machine.id)
        }
        try await launchers.launcherIcon(paint.app.icon, pixels: paint.pixels, of: machine.id)
        #expect(files.icons(in: machine.bundle).isEmpty, "an icon nobody asked for is not kept")
    }

    @Test func anAppThatLeftTheListLosesItsLauncherAndItsIcon() async throws {
        for app in [notepad, paint] {
            try files.saveIcon(app.pixels, hash: app.app.icon, in: machine.bundle)
        }
        let (launchers, _) = launchers()
        _ = try await launchers.launcherApps([notepad.app, paint.app], digest: "d1", of: machine.id)
        let answer = try await launchers.launcherApps([paint.app], digest: "d2", of: machine.id)
        #expect(answer.launchers == [paint.app.id])
        #expect(files.files(in: "win 11") == ["Paint"])
        #expect(files.icons(in: machine.bundle) == [paint.app.icon])
    }

    @Test func anotherBuildWritesEveryLauncherAgainFromItsRecords() async throws {
        for app in [notepad, paint] {
            try files.saveIcon(app.pixels, hash: app.app.icon, in: machine.bundle)
        }
        let (earlier, machines) = launchers(build: "b0")
        _ = try await earlier.launcherApps([notepad.app, paint.app], digest: "d1", of: machine.id)
        let (launchers, _) = launchers(build: "b1", machines: machines)
        let record = await launchers.record(machine: machine.id.description, app: paint.app.id)
        #expect(record?.build == "b0")
        #expect(await launchers.rewrite(machine: machine.id))
        #expect(index()?.launchers.map(\.build) == ["b1", "b1"])
        #expect(files.writes.count == 4)
    }

    @Test func aLauncherThatFailsToBeWrittenAgainKeepsItsEarlierCopy() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (earlier, machines) = launchers(build: "b0")
        _ = try await earlier.launcherApps([notepad.app], digest: "d1", of: machine.id)
        files.state.withLock { $0.failing = ["Notepad"] }
        let (launchers, _) = launchers(build: "b1", machines: machines)
        #expect(await launchers.rewrite(machine: machine.id) == false)
        #expect(index()?.launchers.map(\.build) == ["b0"])
    }

    @Test func theSettingOffRemovesThemAndTakesNone() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, machines) = launchers()
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        machines.change(machine.id) { $0.launchersOn = false }
        await launchers.launchersTurnedOff(machine.id, name: machine.name)
        #expect(files.bundles.isEmpty && index() == nil && files.icons(in: machine.bundle).isEmpty)
        let answer = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        #expect(answer == LauncherIconsWanted(wanted: [], launchers: []))
        #expect(await launchers.record(machine: machine.id.description, app: notepad.app.id) == nil)
    }

    @Test func theFolderFollowsTheMachinesName() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, machines) = launchers()
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        machines.change(machine.id) { $0.name = "Work: PC" }
        await launchers.machineRenamed(machine.id, from: "win 11", to: "Work: PC")
        #expect(Set(files.bundles.keys) == ["Work PC"])
        #expect(index()?.folder == "Work PC")
    }

    @Test func aDeletedMachineTakesItsLaunchersAlongByItsName() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, _) = launchers()
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        await launchers.machineDeleted(machine.id, name: machine.name)
        #expect(files.bundles.isEmpty)
    }

    @Test func opensTheLauncherOfAnAppAndRefusesAnAppWithoutOne() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, _) = launchers()
        _ = try await launchers.launcherApps([notepad.app, paint.app], digest: "d1", of: machine.id)
        try await launchers.openLauncher(of: notepad.app.id, on: machine.id)
        #expect(files.opened == ["win 11/Notepad"])
        await #expect(throws: ServiceError.self) { try await launchers.openLauncher(of: paint.app.id, on: machine.id) }
    }

    func record(_ app: TestApp, file: String? = nil, hash: String? = nil, identifier: String? = nil) -> LauncherRecord {
        LauncherRecord(
            app: app.app.id, name: app.app.name, file: file ?? app.app.name,
            identifier: identifier ?? LauncherNaming.bundleIdentifier(machine: machine.id, app: app.app.id),
            codeDirectoryHash: hash ?? String(repeating: "a", count: 40), build: "b1", icon: app.app.icon)
    }

    func otherMachine(named name: String) -> LauncherMachine {
        LauncherMachine(
            id: VirtualMachineID(UUID(uuidString: "6F1C2B4E-0000-4000-8000-0000000000B3")!), name: name,
            bundle: URL(filePath: "/library/other.osmate"), launchersOn: true)
    }

    @Test func leavesOutRecordsOsmatesdWouldNotHaveWritten() async throws {
        let calculator = TestApp("Microsoft.WindowsCalculator_8wekyb3d8bbwe!App", name: "Calculator", shade: 0x20)
        let terminal = TestApp("Microsoft.WindowsTerminal_8wekyb3d8bbwe!App", name: "Terminal", shade: 0x30)
        let edge = TestApp("MSEdge", name: "Edge", shade: 0x50)
        let elsewhere = LauncherNaming.bundleIdentifier(machine: VirtualMachineID(), app: terminal.app.id)
        let records = [
            record(notepad), record(paint, file: "../../Paint"),
            record(calculator, hash: String(repeating: "A", count: 40)), record(terminal, identifier: elsewhere),
            record(edge, file: "Edge..app"),
        ]
        try files.saveIndex(LauncherIndex(folder: "win 11", launchers: records), in: machine.bundle)
        let (launchers, _) = launchers()
        #expect(await launchers.record(machine: machine.id.description, app: notepad.app.id) == record(notepad))
        for app in [paint, calculator, terminal, edge] {
            #expect(await launchers.record(machine: machine.id.description, app: app.app.id) == nil)
        }
        for folder in ["../win 11", "..", "/tmp", ".hidden"] {
            try files.saveIndex(LauncherIndex(folder: folder, launchers: [record(notepad)]), in: machine.bundle)
            #expect(await launchers.record(machine: machine.id.description, app: notepad.app.id) == nil)
        }
    }

    @Test func recordsOfAFolderThatIsNotACleanNameAreWrittenAnewInTheMachinesFolder() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        try files.saveIndex(LauncherIndex(folder: "../elsewhere", launchers: [record(notepad)]), in: machine.bundle)
        let (launchers, _) = launchers()
        let answer = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        #expect(answer.launchers == [notepad.app.id])
        #expect(files.bundles.keys.sorted() == ["win 11"])
        #expect(index()?.folder == "win 11")
    }

    @Test func aRecordIsFoundWhileALauncherIsBeingWritten() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, _) = launchers()
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        try files.saveIcon(paint.pixels, hash: paint.app.icon, in: machine.bundle)
        files.state.withLock { $0.held = true }
        let writing = Task { try await launchers.launcherApps([notepad.app, paint.app], digest: "d2", of: machine.id) }
        for _ in 0..<500 where !files.holding {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard files.holding else {
            files.letGo()
            _ = try await writing.value
            Issue.record("the second list wrote nothing")
            return
        }
        let files = files
        let found = await withTaskGroup(of: String?.self) { group in
            group.addTask { await launchers.record(machine: machine.id.description, app: notepad.app.id)?.app }
            group.addTask {
                // A lookup that waits for the write would wait for good.
                try? await Task.sleep(for: .seconds(10))
                files.letGo()
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        files.letGo()
        _ = try await writing.value
        #expect(found == notepad.app.id, "the lookup answered while the write was held")
        #expect(files.files(in: "win 11") == ["Notepad", "Paint"])
    }

    @Test func twoMachinesOfOneNameGetFoldersOfTheirOwn() async throws {
        let other = otherMachine(named: "Win 11")
        for bundle in [machine.bundle, other.bundle] {
            try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: bundle)
        }
        let machines = FakeLauncherMachines([machine, other])
        let (launchers, _) = launchers(machines: machines)
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: other.id)
        #expect(files.index(in: other.bundle)?.folder == "Win 11 2")
        #expect(files.bundles["win 11"]?["Notepad"]?.machine == machine.id)
        #expect(files.bundles["Win 11 2"]?["Notepad"]?.machine == other.id)
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: other.id)
        #expect(files.index(in: other.bundle)?.folder == "Win 11 2", "it keeps its folder")
        await launchers.machineDeleted(other.id, name: other.name)
        #expect(files.bundles["Win 11 2"] == nil)
        #expect(files.files(in: "win 11") == ["Notepad"], "the other machine's launcher stays")
    }

    @Test func aMachineInAFolderItSharedMovesOutWithoutTakingTheOthers() async throws {
        let other = otherMachine(named: "win 11")
        for bundle in [machine.bundle, other.bundle] {
            try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: bundle)
        }
        let (earlier, machines) = launchers(machines: FakeLauncherMachines([machine]))
        _ = try await earlier.launcherApps([notepad.app], digest: "d1", of: machine.id)
        let theirs = LauncherRecord(
            app: notepad.app.id, name: "Notepad", file: "Notepad 2",
            identifier: LauncherNaming.bundleIdentifier(machine: other.id, app: notepad.app.id),
            codeDirectoryHash: String(repeating: "b", count: 40), build: "b1", icon: notepad.app.icon)
        try files.saveIndex(LauncherIndex(folder: "win 11", launchers: [theirs]), in: other.bundle)
        files.state.withLock { state in
            state.folders["win 11"]?["Notepad 2"] = LauncherBundle(
                machine: other.id, app: notepad.app, identifier: theirs.identifier, folder: "win 11",
                file: "Notepad 2", build: "b1", pixels: notepad.pixels)
        }
        machines.add(other)
        let (launchers, _) = launchers(machines: machines)
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        #expect(index()?.folder == "win 11 2")
        #expect(files.bundles["win 11 2"]?["Notepad"]?.machine == machine.id)
        #expect(files.files(in: "win 11") == ["Notepad 2"], "only its own launcher left the shared folder")
    }

    @Test func aLauncherNeverTakesTheNameOfABundleThatIsNotItsMachines() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        files.state.withLock { $0.strangers["win 11"] = ["Notepad"] }
        let (launchers, _) = launchers()
        let answer = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        #expect(answer.launchers == [notepad.app.id])
        #expect(files.files(in: "win 11") == ["Notepad 2"])
        #expect(index()?.launchers.map(\.file) == ["Notepad 2"])
    }

    @Test func aChangeOfCaseAloneMovesTheFolder() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, machines) = launchers()
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        machines.change(machine.id) { $0.name = "Win 11" }
        await launchers.machineRenamed(machine.id, from: "win 11", to: "Win 11")
        #expect(Set(files.bundles.keys) == ["Win 11"])
        #expect(index()?.folder == "Win 11")
    }

    @Test func aMachineOsmatesdDoesNotKnowIsRefused() async throws {
        let (launchers, _) = launchers()
        await #expect(throws: ServiceError.self) {
            _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: VirtualMachineID())
        }
        #expect(await launchers.record(machine: "not an identifier", app: notepad.app.id) == nil)
    }
}
