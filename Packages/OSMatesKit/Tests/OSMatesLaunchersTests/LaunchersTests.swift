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
        #expect(files.folders.isEmpty && index() == nil && files.icons(in: machine.bundle).isEmpty)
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
        #expect(Set(files.folders.keys) == ["Work PC"])
        #expect(index()?.folder == "Work PC")
    }

    @Test func aDeletedMachineTakesItsLaunchersAlongByItsName() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, _) = launchers()
        _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: machine.id)
        await launchers.machineDeleted(machine.id, name: machine.name)
        #expect(files.folders.isEmpty)
    }

    @Test func opensTheLauncherOfAnAppAndRefusesAnAppWithoutOne() async throws {
        try files.saveIcon(notepad.pixels, hash: notepad.app.icon, in: machine.bundle)
        let (launchers, _) = launchers()
        _ = try await launchers.launcherApps([notepad.app, paint.app], digest: "d1", of: machine.id)
        try await launchers.openLauncher(of: notepad.app.id, on: machine.id)
        #expect(files.opened == ["win 11/Notepad"])
        await #expect(throws: ServiceError.self) { try await launchers.openLauncher(of: paint.app.id, on: machine.id) }
    }

    @Test func aMachineOsmatesdDoesNotKnowIsRefused() async throws {
        let (launchers, _) = launchers()
        await #expect(throws: ServiceError.self) {
            _ = try await launchers.launcherApps([notepad.app], digest: "d1", of: VirtualMachineID())
        }
        #expect(await launchers.record(machine: "not an identifier", app: notepad.app.id) == nil)
    }
}
