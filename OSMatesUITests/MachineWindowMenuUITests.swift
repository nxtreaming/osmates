import AppKit
import OSMatesDomain
import XCTest

// The machine window's Machine menu from the engine, and I/O with the person's input, discs and sound (ADR-0048).
final class VirtualizationMenuUITests: TestGuestWindowUITestCase {
    // A spec file's machine: no snapshots, settings or restart of its own; the app shows its agents' work.
    func testTheMachineMenuListsTheEnginesActions() {
        XCTAssertEqual(
            machineMenuTitles(),
            [
                "Pause", "Suspend", "Shut Down", "Restart", "Force Stop…", "Take Snapshot…", "Show Snapshots",
                "Machine Settings…", "Show in Library", "Show Agent Activity", "Show Recordings", "Take Control",
                "Resume Agent", "End Agent Session", "Undo Agent Session…",
            ])
        _ = openMachineMenu()
        for title in ["Pause", "Shut Down", "Force Stop…", "Show in Library", "Show Agent Activity", "Show Recordings"]
        {
            expectMachineItem(title, enabled: true)
        }
        for title in [
            "Suspend", "Restart", "Take Snapshot…", "Show Snapshots", "Machine Settings…", "Take Control",
            "Resume Agent", "End Agent Session", "Undo Agent Session…",
        ] {
            expectMachineItem(title, enabled: false)
        }
        worker.typeKey(.escape, modifierFlags: [])
    }

    // Show in Library selects this machine in the library, whichever machine it showed (ADR-0155).
    func testShowInLibrarySelectsTheMachine() throws {
        let other = UITestSupport.uniqueName()
        try UITestSupport.createMachine(other)
        defer { UITestSupport.remove(other) }
        let app = UITestSupport.launch()
        defer { app.terminate() }
        XCTAssertTrue(app.row(other).waitForExistence(timeout: 30))
        app.row(other).click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { app.row(other).isSelected })

        worker.activate()
        chooseMachineMenu("Show in Library")

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { app.row(self.machineName).isSelected })
        XCTAssertFalse(app.row(other).isSelected)
    }

    // ⌘R is Start or Resume, never Pause: a released keyboard's ⌘R leaves a running machine alone and resumes a
    // paused one, whose item then says Resume.
    func testCommandRResumesAndNeverPauses() {
        capture()
        releaseWithTheChord()
        worker.typeKey("r", modifierFlags: .command)
        Thread.sleep(forTimeInterval: 2)
        XCTAssertEqual(status?.state, .running)

        toolbarButton("Pause").click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .paused })
        XCTAssertEqual(machineMenuTitles().first, "Resume")
        worker.typeKey("r", modifierFlags: .command)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .running })
    }

    func testTheIOMenuHoldsTheWindowsInput() {
        let menu = openIOMenu()
        for title in ["Capture Keyboard", "Send Keys", "Keyboard Shortcuts", "Disc", "Network Access"] {
            XCTAssertTrue(menu.menuItems[title].exists, "I/O > \(title)")
        }
        XCTAssertFalse(menu.menuItems["Clipboard"].exists, "a Linux machine's clipboard is not shared")
        XCTAssertFalse(worker.menuBars.menuBarItems["Machine"].menuItems["Send Keys"].exists)
        worker.typeKey(.escape, modifierFlags: [])
        let help = worker.menuBars.menuBarItems["Help"]
        help.click()
        XCTAssertTrue(help.menuItems["OSMates Help"].exists)
        worker.typeKey(.escape, modifierFlags: [])
    }

    func testCapturesAgainFromTheIOMenu() {
        capture()
        releaseWithTheChord()

        chooseIOMenu("Capture Keyboard")

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.isCaptured })
        chooseIOMenu("Release Keyboard")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.displayValue == "Keyboard released" })
    }

    // The test guest's init ignores Ctrl+Alt+Delete, so the keys arrive and the guest keeps running.
    func testSendsKeysFromTheIOMenu() {
        let mark = console.count
        ioSubmenu("Send Keys").menuItems["Ctrl+Alt+Delete"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_DELETE 0") })
        let keys = events(since: mark)
        XCTAssertTrue(keys.contains("KEY_LEFTCTRL 1") && keys.contains("KEY_LEFTALT 1"), "\(keys)")
        XCTAssertEqual(status?.state, .running)
    }

    // A spec file's machine has no snapshots, so the menu item and the toolbar's stay off.
    func testTakeSnapshotIsOffForASpecFilesMachine() {
        _ = openMachineMenu()
        expectMachineItem("Take Snapshot…", enabled: false)
        worker.typeKey(.escape, modifierFlags: [])
        showToolbar()
        XCTAssertFalse(window.toolbars.buttons["Take Snapshot"].isEnabled)
    }
}

final class EngineMenuUITests: EngineWindowUITestCase {
    // AX does not expose the toolbar Sound symbol's description, so it needs visual inspection (ADR-0099).
    func testSoundMenuMutesTheMachine() throws {
        func muted() -> Bool? {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return (try? UITestSupport.osmates("vm", "info", spec.id.description, "--json")).flatMap {
                try? decoder.decode(MachineInfo.self, from: Data($0.utf8))
            }?.sound?.settings.muted
        }
        func openMute() -> XCUIElement {
            let mute = ioSubmenu("Sound").menuItems["machine.sound.mute"]
            XCTAssertTrue(mute.waitForExistence(timeout: 5))
            return mute
        }
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { muted() == true }, "a spec file without sound is quiet")
        showToolbar()
        XCTAssertTrue(window.toolbars.descendants(matching: .any)["Sound"].firstMatch.exists)
        var mute = openMute()
        XCTAssertEqual(mute.value as? Int, 1, "Mute is checked")
        XCTAssertTrue(worker.menuBars.menuBarItems["I/O"].menuItems["Status"].exists, "the status lines' header")

        mute.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { muted() == false })
        mute = openMute()
        XCTAssertEqual(mute.value as? Int, 0, "Mute is unchecked")

        mute.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { muted() == true })
        mute = openMute()
        XCTAssertEqual(mute.value as? Int, 1, "Mute is checked again")
        worker.typeKey(.escape, modifierFlags: [])
    }

    // The engine's Windows-style machine captures the pointer from I/O, with ⌃⌘P.
    func testTheIOMenuOffersThePointer() {
        let menu = openIOMenu()
        XCTAssertTrue(menu.menuItems["Capture Pointer"].exists)
        worker.typeKey(.escape, modifierFlags: [])
    }
}

// ADR-0152: I/O > Disc > Insert Disc… opens an Open panel on the window, the disc goes in while the machine runs, and
// Eject “name” takes it out; the firmware holds no disc, so the eject is at once.
final class EngineDiscMenuUITests: MachineWindowUITestCase {
    override func setUp() async throws {
        try await super.setUp()
        try await startFirmware(discDrives: [DiscDrive()])
    }

    func disc() -> URL? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let info = (try? UITestSupport.osmates("vm", "info", spec.id.description, "--json")).flatMap {
            try? decoder.decode(MachineInfo.self, from: Data($0.utf8))
        }
        return info?.discDrives?.first?.disc
    }

    func testInsertsAndEjectsADisc() throws {
        let image = try UITestSupport.discImage(labelled: "OSMUI", in: work)
        XCTAssertNil(disc())

        ioSubmenu("Disc").menuItems["Insert Disc…"].click()
        try UITestSupport.choose(image, in: worker)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 20) { self.disc()?.lastPathComponent == image.lastPathComponent },
            "vm info's disc is \(disc()?.path ?? "none"), the window says "
                + "\(window.sheets.staticTexts.allElementsBoundByIndex.map(UITestSupport.text(of:)))")

        var menu = ioSubmenu("Disc")
        XCTAssertTrue(menu.menuItems["Change Disc…"].exists)
        let eject = menu.menuItems["Eject “\(image.lastPathComponent)”"]
        XCTAssertTrue(eject.exists && eject.isEnabled)
        eject.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 20) { self.disc() == nil })
        menu = ioSubmenu("Disc")
        XCTAssertTrue(menu.menuItems["Insert Disc…"].exists)
        XCTAssertFalse(menu.menuItems["Eject"].isEnabled, "nothing to eject")
        worker.typeKey(.escape, modifierFlags: [])
    }
}
