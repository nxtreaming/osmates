import Foundation
import OSMatesDomain
import OSMatesLaunchers
import Testing

// What a machine's launchers become for the guest's list (ADR-0249 point 12).
@Suite struct LauncherPlanTests {
    let machine = VirtualMachineID(UUID(uuidString: "6F1C2B4E-0000-4000-8000-0000000000A1")!)
    let notepad = GuestApp(
        id: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", name: "Notepad", icon: LauncherPlanTests.hash("a"))
    let paint = GuestApp(id: "Microsoft.Paint_8wekyb3d8bbwe!App", name: "Paint", icon: LauncherPlanTests.hash("b"))

    static func hash(_ digit: Character) -> String {
        String(repeating: digit, count: 64)
    }

    func record(_ app: GuestApp, file: String? = nil, build: String = "b1") -> LauncherRecord {
        LauncherRecord(
            app: app.id, name: app.name, file: file ?? app.name,
            identifier: LauncherNaming.bundleIdentifier(machine: machine, app: app.id), codeDirectoryHash: "00",
            build: build, icon: app.icon)
    }

    @Test func eachAppWithItsIconGetsALauncherNamedForIt() {
        let plan = LauncherPlan(
            machine: machine, apps: [notepad, paint], current: [], icons: [notepad.icon], build: "b1")
        #expect(plan.writes.map(\.file) == ["Notepad"])
        #expect(plan.writes.first?.identifier == LauncherNaming.bundleIdentifier(machine: machine, app: notepad.id))
        #expect(plan.removals.isEmpty && plan.kept.isEmpty)
    }

    @Test func aLauncherAsItShouldBeStays() {
        let plan = LauncherPlan(
            machine: machine, apps: [notepad], current: [record(notepad)], icons: [notepad.icon], build: "b1")
        #expect(plan.isEmpty)
        #expect(plan.kept == [record(notepad)])
    }

    @Test func anotherBuildWritesItAgainInItsPlace() {
        let plan = LauncherPlan(
            machine: machine, apps: [notepad], current: [record(notepad, build: "b0")], icons: [notepad.icon],
            build: "b1")
        #expect(
            plan.writes == [LauncherPlan.Write(app: notepad, file: "Notepad", identifier: record(notepad).identifier)])
    }

    @Test func aNewIconWithoutItsPixelsKeepsTheLauncherItHas() {
        var changed = notepad
        changed.icon = Self.hash("c")
        let plan = LauncherPlan(
            machine: machine, apps: [changed], current: [record(notepad)], icons: [notepad.icon], build: "b1")
        #expect(plan.isEmpty && plan.kept == [record(notepad)])
    }

    @Test func aRenamedAppGetsItsNewNameAndLeavesTheOld() {
        var renamed = notepad
        renamed.name = "Notepad Classic"
        let plan = LauncherPlan(
            machine: machine, apps: [renamed], current: [record(notepad)], icons: [notepad.icon], build: "b1")
        #expect(plan.writes.map(\.file) == ["Notepad Classic"])
        #expect(plan.writes.first?.replacing == "Notepad")
    }

    @Test func anAppThatLeftLosesItsLauncher() {
        let plan = LauncherPlan(
            machine: machine, apps: [paint], current: [record(notepad), record(paint)], icons: [paint.icon],
            build: "b1")
        #expect(plan.removals == ["Notepad"])
        #expect(plan.kept == [record(paint)])
    }

    @Test func twoAppsOfOneNameAreNumberedWithoutCase() {
        let other = GuestApp(
            id: "{F38BF404-1D43-42F2-9305-67DE0B28FC23}\\notepad.exe", name: "NOTEPAD", icon: Self.hash("d"))
        let plan = LauncherPlan(
            machine: machine, apps: [other, notepad], current: [record(notepad)], icons: [notepad.icon, other.icon],
            build: "b1")
        #expect(plan.kept == [record(notepad)])
        #expect(plan.writes.map(\.file) == ["NOTEPAD 2"])
    }

    @Test func atMost256AppsOfTheListInItsOrder() {
        let apps = (0..<300).map { GuestApp(id: "app\($0)", name: "App \($0)", icon: Self.hash("e")) }
        let plan = LauncherPlan(machine: machine, apps: apps, current: [], icons: [Self.hash("e")], build: "b1")
        #expect(plan.writes.count == LauncherPlan.maximumLaunchers)
        #expect(plan.writes.last?.app.id == "app255")
    }

    @Test func anAppListedTwiceGetsOneLauncher() {
        let plan = LauncherPlan(
            machine: machine, apps: [notepad, notepad], current: [], icons: [notepad.icon], build: "b1")
        #expect(plan.writes.count == 1)
    }

    @Test func namesFollowTheRulesOfAFileName() {
        #expect(
            LauncherNaming.fileName(appName: "  .Visual Studio: Code/Insiders\u{7}  ", taken: [])
                == "Visual Studio CodeInsiders")
        #expect(LauncherNaming.fileName(appName: "...", taken: []) == "App")
        #expect(LauncherNaming.fileName(appName: String(repeating: "x", count: 90), taken: []).count == 64)
        #expect(LauncherNaming.fileName(appName: "Paint", taken: ["paint", "Paint 2"]) == "Paint 3")
        #expect(LauncherNaming.folderName(machineName: "win/11") == "win11")
    }

    @Test func anIdentifierHoldsNoGuestText() {
        let identifier = LauncherNaming.bundleIdentifier(machine: machine, app: notepad.id)
        #expect(identifier.hasPrefix(LauncherStore.identifierPrefix))
        #expect(
            identifier.dropFirst(LauncherStore.identifierPrefix.count).isASCIIHex(count: 32, allowingUppercase: false))
        #expect(identifier != LauncherNaming.bundleIdentifier(machine: VirtualMachineID(), app: notepad.id))
    }

    @Test func aLauncherLeavesTheNamesOfOtherBundlesAlone() {
        let plan = LauncherPlan(
            machine: machine, apps: [notepad, paint], current: [record(paint)], icons: [notepad.icon, paint.icon],
            build: "b1", taken: ["notepad", "Paint"])
        #expect(plan.writes.map(\.file) == ["Notepad 2", "Paint 2"])
        #expect(plan.writes.allSatisfy { $0.replacing == nil }, "the bundle in its place is not its own")
        #expect(plan.removals.isEmpty && plan.kept.isEmpty)
    }
}
