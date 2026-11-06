import AppKit
import Darwin
import OSMatesDomain
import OSMatesImages
import OSMatesPresentation
import XCTest

// One worker bundle id, so these run alone (ADR-0048); an earlier test's machine ends first (ADR-0047 point 16).
@MainActor
class MachineWindowUITestCase: UITestCase {
    var machineName = ""
    var spec: VirtualMachineSpec!
    var work: URL!
    var worker: XCUIApplication!
    private var workers: Set<pid_t> = []
    private var toolbars: [UITestSupport.SavedDefault] = []

    static let workerBundle = "com.osmates.OSMates.Worker"
    static var workerApp: URL {
        UITestSupport.products.appending(path: "OSMates.app/Contents/Helpers/OSMatesWorker.app")
    }

    override func setUp() async throws {
        removeLeftoverOverrides()
        let left = Self.endMachinesEarlierTestsLeft()
        try XCTSkipIf(!left.isEmpty, "An earlier UI test's worker \(left) still runs after Quit and Force Quit.")
        try XCTSkipIf(
            !NSRunningApplication.runningApplications(withBundleIdentifier: Self.workerBundle).isEmpty,
            "Another machine's worker runs; stop it so that the worker's proxy names this test's.")
        toolbars = Self.toolbarConfigurations.map { UITestSupport.SavedDefault(domain: Self.workerBundle, key: $0) }
        work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-ui-\(UUID().uuidString.prefix(8))", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    // The worker saves a toolbar's configuration, shown or hidden, as it changes, for each kind of machine.
    static var toolbarConfigurations: [String] {
        (GuestOperatingSystem.allCases.map(Optional.some) + [nil]).map { system in
            "NSToolbar Configuration \(MachineTraits(engine: .virtualization, system: system).toolbarIdentifier)"
        }
    }

    // Turned off, not shut down: the firmware and the test guest ignore the power button for ADR-0049's 30 seconds.
    // The toolbars' configurations go back once the worker ended, which teardown blocks run before.
    override func tearDown() async throws {
        var running: [pid_t] = []
        if let spec {
            let status = self.status
            if let pid = status?.workerProcessIdentifier {
                workers.insert(pid)
            }
            let stopped = Self.stop(spec.id, in: status?.state)
            running = workers.filter { !Self.end(worker: $0, afterAStop: stopped) }.sorted()
        }
        for toolbar in toolbars {
            toolbar.restore()
        }
        if let spec, !running.isEmpty {
            let folder = work?.path ?? "its folder"
            XCTFail("\(spec.name)'s worker \(running) still runs after Quit and Force Quit; \(folder) stays.")
            return
        }
        if let work {
            try? FileManager.default.removeItem(at: work)
        }
    }

    // Only machines named as UITestSupport.uniqueName names them, never the person's.
    static func endMachinesEarlierTestsLeft() -> [pid_t] {
        let left = ((try? UITestSupport.listing())?.machines ?? []).filter { machine in
            machine.configuration == nil && machine.status.name.wholeMatch(of: /ui[a-z-]*-[0-9a-f]{8}/) != nil
        }
        return left.compactMap { machine in
            let stopped = stop(machine.id, in: machine.status.state)
            guard let pid = machine.status.workerProcessIdentifier, !end(worker: pid, afterAStop: stopped) else {
                return nil
            }
            return pid
        }
    }

    // A suspended machine's stop discards its memory (ADR-0064 point 18).
    private static func stop(_ machine: VirtualMachineID, in state: VirtualMachineState?) -> Bool {
        switch state {
        case .suspended?:
            _ = try? UITestSupport.osmates("vm", "stop", machine.description, "--discard")
            return false
        case let state? where state.isFinal:
            return false
        default:
            _ = try? UITestSupport.osmates("vm", "stop", machine.description, "--force")
            return true
        }
    }

    // A stop from the window keeps a spec file machine's worker open (ADR-0048 point 16), so it is asked to quit.
    private static func end(worker pid: pid_t, afterAStop stopped: Bool) -> Bool {
        let ended = { NSRunningApplication(processIdentifier: pid)?.bundleIdentifier != workerBundle }
        if stopped, UITestSupport.waitUntil(timeout: 30, ended) {
            return true
        }
        guard let app = NSRunningApplication(processIdentifier: pid), app.bundleIdentifier == workerBundle else {
            return true
        }
        app.terminate()
        if UITestSupport.waitUntil(timeout: 10, ended) {
            return true
        }
        app.forceTerminate()
        return UITestSupport.waitUntil(timeout: 10, ended)
    }

    // Starts the machine from a spec file and waits for its window, which the test then clicks to make it key; a
    // machine without a display has none.
    func start(_ spec: VirtualMachineSpec, waitsForWindow: Bool = true) throws {
        self.spec = spec
        machineName = spec.name
        let url = work.appending(path: "spec.json")
        try JSONEncoder().encode(spec).write(to: url)
        try UITestSupport.osmates("vm", "start", url.path)
        try UITestSupport.require(
            UITestSupport.waitUntil(timeout: 60) { self.status?.state == .running }, "\(spec.name) runs")
        if let pid = status?.workerProcessIdentifier {
            workers.insert(pid)
        }
        worker = XCUIApplication(url: Self.workerApp)
        if waitsForWindow {
            try UITestSupport.require(window.waitForExistence(timeout: 30), "\(spec.name)'s window")
        }
    }

    var status: VirtualMachineStatus? {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let listing = (try? UITestSupport.osmates("vm", "list", "--json")).flatMap {
            try? decoder.decode(LibraryListing.self, from: Data($0.utf8))
        }
        return listing?.machines.map(\.status).first { $0.id == spec.id }
    }

    var window: XCUIElement {
        UITestSupport.machineWindow(machineName, of: worker)
    }

    var display: XCUIElement {
        window.descendants(matching: .any)["machine-display"]
    }

    var displayValue: String? {
        display.value as? String
    }

    // The state page in the display's place while paused, and the window's content once stopped (ADR-0048).
    var page: XCUIElement {
        window.descendants(matching: .any)["machine-page"]
    }

    // "start", "resume" or "cancelStart".
    func pageButton(_ action: String) -> XCUIElement {
        window.descendants(matching: .any)["page.\(action)"]
    }

    // macOS reads a window's title and subtitle as one, "name – subtitle".
    func showsSubtitle(_ text: String, within timeout: TimeInterval = 5) -> Bool {
        UITestSupport.waitUntil(timeout: timeout) { self.window.title == "\(self.machineName) – \(text)" }
    }

    // The value goes on to say where the Mac's system shortcuts go (ADR-0054).
    var isCaptured: Bool {
        displayValue?.hasPrefix("Keyboard captured") == true
    }

    var console: String {
        guard let log = spec.serialConsoleLog, let text = try? String(contentsOf: log, encoding: .utf8) else {
            return ""
        }
        return text.replacing(#/\x1B\[[0-9;:=?]*[A-Za-z]/#, with: "").replacingOccurrences(of: "\r", with: "")
    }

    func consoleShows(_ text: String, within timeout: TimeInterval = 15) -> Bool {
        UITestSupport.waitUntil(timeout: timeout) { self.console.contains(text) }
    }

    // The console's bytes and what the test read of them tell lost typing from a console read wrong.
    func expectConsole(
        _ text: String, within timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line
    ) {
        guard !consoleShows(text, within: timeout) else { return }
        let raw = spec.serialConsoleLog.flatMap { try? Data(contentsOf: $0) } ?? Data()
        let bytes = XCTAttachment(data: raw, uniformTypeIdentifier: "public.data")
        bytes.name = "console.log"
        bytes.lifetime = .keepAlways
        add(bytes)
        let read = XCTAttachment(string: console)
        read.name = "console as the test reads it"
        read.lifetime = .keepAlways
        add(read)
        XCTFail(
            "the console never showed \(text.debugDescription) in \(Int(timeout)) s; the display reads "
                + "\(displayValue ?? "nothing"), the front process is "
                + "\(UITestSupport.frontmostProcess().map(String.init) ?? "none") (the worker's "
                + "\(status?.workerProcessIdentifier.map(String.init) ?? "none")); it ends "
                + "\(String(console.suffix(160)).debugDescription)", file: file, line: line)
    }

    // A click into the display captures the keyboard once the window is key; the first click only makes it key, and a
    // window the CLI started takes no keys until then (ADR-0074).
    func capture() {
        display.click()
        if !isCaptured {
            display.click()
        }
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.isCaptured })
    }

    func releaseWithTheChord(file: StaticString = #filePath, line: UInt = #line) {
        XCUIElement.perform(withKeyModifiers: [.control, .option]) {}
        expectReleased(file: file, line: line)
    }

    // VoiceOver turns the chord off (ADR-0048); a failure says what the display, macOS and the keyboard showed.
    func expectReleased(
        _ guest: @autoclosure () -> String = "", file: StaticString = #filePath, line: UInt = #line
    ) {
        guard !UITestSupport.waitUntil(timeout: 5, { self.displayValue == "Keyboard released" }) else { return }
        let seen = guest()
        XCTFail(
            "the chord did not release: the display reads \(displayValue ?? "nothing"), VoiceOver is "
                + "\(NSWorkspace.shared.isVoiceOverEnabled ? "on" : "off"), the front process is "
                + "\(UITestSupport.frontmostProcess().map(String.init) ?? "none") (the worker's "
                + "\(status?.workerProcessIdentifier.map(String.init) ?? "none")), the window is "
                + "\(window.exists ? "there" : "gone"), the modifiers down are "
                + "\(CGEventSource.flagsState(.combinedSessionState).rawValue)" + (seen.isEmpty ? "" : ", \(seen)"),
            file: file, line: line)
    }

    // The Machine menu's own item: the Apple menu has a Shut Down too.
    func openMachineMenu() -> XCUIElement {
        let menu = worker.menuBars.menuBarItems["Machine"]
        menu.click()
        return menu
    }

    func chooseMachineMenu(_ title: String) {
        openMachineMenu().menuItems[title].click()
    }

    func toolbarButton(_ label: String) -> XCUIElement {
        showToolbar()
        return window.toolbars.buttons[label]
    }

    // A worker that ended in full screen used to save the toolbar hidden; tearDown puts the saved configuration back.
    func showToolbar() {
        guard !window.toolbars.firstMatch.exists else { return }
        let view = worker.menuBars.menuBarItems["View"]
        view.click()
        view.menuItems["Show Toolbar"].click()
        XCTAssertTrue(window.toolbars.firstMatch.waitForExistence(timeout: 5), "View > Show Toolbar")
    }

    // The engine's firmware shell, at 1280 x 800, which echoes what it is typed on its console; with a suspension place,
    // it suspends there (ADR-0064).
    func startFirmware(suspension: URL? = nil, discDrives: [DiscDrive]? = nil) async throws {
        let firmware = try await ImageCache(unpacker: .inThisProcess).firmware(.edk2)
        let variables = work.appending(path: "variables.fd")
        try FileManager.default.copyItem(at: firmware.variables, to: variables)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: variables.path)
        try start(
            VirtualMachineSpec(
                name: UITestSupport.uniqueName("uiengine"), cpuCount: 2, memorySize: 1 << 30,
                boot: .firmware(FirmwareBoot(code: firmware.code, variables: variables, processor: .standard)),
                discDrives: discDrives, display: DisplaySpec(width: 1280, height: 800),
                serialConsoleLog: work.appending(path: "console.log"), suspension: suspension))
        try UITestSupport.require(
            UITestSupport.waitUntil(timeout: 60) { self.console.hasSuffix("Shell> ") }, "the firmware's shell")
    }
}

// The Linux test guest on Virtualization.framework, whose evtest reports what reaches its input devices.
class TestGuestWindowUITestCase: MachineWindowUITestCase {
    // Where the machine saves its memory to suspend, in the test's folder; none by default.
    var suspensionPlace: URL? { nil }

    override func setUp() async throws {
        try await super.setUp()
        let guest = try XCTUnwrap(
            ProcessInfo.processInfo.environment["OSMATES_TEST_GUEST"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) },
            "make uitest names the test guest in OSMATES_TEST_GUEST")
        try start(
            VirtualMachineSpec(
                name: UITestSupport.uniqueName("uivz"), cpuCount: 1, memorySize: 512 << 20,
                boot: .linuxKernel(
                    LinuxKernelBoot(
                        kernel: guest.appending(path: "Image"),
                        initialRamdisk: guest.appending(path: "initramfs.cpio.gz"),
                        commandLine: "console=hvc0")),
                display: DisplaySpec(width: 1024, height: 768), serialConsoleLog: work.appending(path: "console.log"),
                suspension: suspensionPlace))
        try UITestSupport.require(
            consoleShows("OSMATES-TEST-GUEST input-device event1", within: 60), "the test guest's evtest")
        // evtest prints a device's capabilities before it reports events.
        try await Task.sleep(for: .seconds(2))
    }

    // The guest's input events since `mark`, as "KEY_A 1".
    func events(since mark: Int) -> [String] {
        console.dropFirst(mark).split(separator: "\n").compactMap { line in
            guard line.hasPrefix("Event: time"), let code = line.firstMatch(of: /\(([A-Z_0-9]+)\), value (-?\d+)/)
            else { return nil }
            return "\(code.output.1) \(code.output.2)"
        }
    }
}

final class VirtualizationWindowUITests: TestGuestWindowUITestCase {
    func testForwardsKeysWhileCaptured() {
        capture()
        let mark = console.count

        display.typeKey("a", modifierFlags: [])

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_A 0") })
        XCTAssertEqual(events(since: mark).filter { $0.hasPrefix("KEY_A") }, ["KEY_A 1", "KEY_A 0"])
    }

    // ⌘Q is the guest's while the window holds the keyboard: in Mac Style, the default, Control reaches it before Q,
    // the worker asks nothing and runs on (ADR-0054, ADR-0091).
    func testSendsCommandShortcutsToTheGuest() {
        capture()
        let mark = console.count

        display.typeKey("q", modifierFlags: .command)

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_Q 0") })
        let keys = events(since: mark).filter { $0.hasPrefix("KEY_") }
        let control = keys.firstIndex(of: "KEY_LEFTCTRL 1")
        XCTAssertNotNil(control, "\(keys)")
        XCTAssertLessThan(control ?? .max, keys.firstIndex(of: "KEY_Q 1") ?? -1, "\(keys)")
        XCTAssertFalse(keys.contains("KEY_LEFTMETA 1"), "\(keys)")
        XCTAssertFalse(window.sheets.firstMatch.waitForExistence(timeout: 3), "no question")
        XCTAssertEqual(status?.state, .running)
        XCTAssertNotNil(status?.workerProcessIdentifier.flatMap { NSRunningApplication(processIdentifier: $0) })
    }

    // The guest sees Control and Option go down and up, and nothing else.
    func testReleaseChordReachesTheGuestAsModifiersOnly() {
        capture()
        let mark = console.count

        releaseWithTheChord()

        let keys = Set(events(since: mark).filter { $0.hasPrefix("KEY_") })
        XCTAssertEqual(keys, ["KEY_LEFTCTRL 1", "KEY_LEFTCTRL 0", "KEY_LEFTALT 1", "KEY_LEFTALT 0"])
    }

    func testSendsNothingWhileReleased() {
        capture()
        releaseWithTheChord()
        let mark = console.count

        display.typeKey("b", modifierFlags: [])
        Thread.sleep(forTimeInterval: 2)

        XCTAssertFalse(events(since: mark).contains { $0.hasPrefix("KEY_B") })
    }

    // The click that makes the window key only does that: the guest sees no button.
    func testIgnoresTheActivatingClick() {
        capture()
        worker.menuBars.menuBarItems.element(boundBy: 1).click()
        worker.menuBars.menuItems["About OSMates"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.displayValue == "Keyboard released" })
        // Away from the About window, which opens in the middle of the screen.
        let corner = display.coordinate(withNormalizedOffset: CGVector(dx: 0.1, dy: 0.1))
        let mark = console.count

        corner.click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.isCaptured })
        Thread.sleep(forTimeInterval: 2)
        XCTAssertFalse(events(since: mark).contains { $0.hasPrefix("BTN_LEFT") }, "\(events(since: mark))")
        corner.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("BTN_LEFT 1") })
    }

    // A key the person still holds goes up in the guest when the window stops being key, here to the Force Stop alert.
    func testLiftsHeldKeysWhenTheWindowLosesFocus() {
        capture()
        let mark = console.count

        XCUIElement.perform(withKeyModifiers: .shift) {
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_LEFTSHIFT 1") })
            self.chooseMachineMenu("Force Stop…")
            XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_LEFTSHIFT 0") })
        }

        window.sheets.buttons["Cancel"].click()
        XCTAssertEqual(status?.state, .running)
    }

    func testCapturesAgainFromTheMachineMenu() {
        capture()
        releaseWithTheChord()

        chooseMachineMenu("Capture Keyboard")

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.isCaptured })
        chooseMachineMenu("Release Keyboard")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.displayValue == "Keyboard released" })
    }

    // The test guest's init ignores Ctrl+Alt+Delete, so the keys arrive and the guest keeps running.
    func testSendsKeysFromTheKeysMenu() {
        let mark = console.count
        let machine = openMachineMenu()
        machine.menuItems["Send Keys"].hover()
        machine.menuItems["Ctrl+Alt+Delete"].click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: mark).contains("KEY_DELETE 0") })
        let keys = events(since: mark)
        XCTAssertTrue(keys.contains("KEY_LEFTCTRL 1") && keys.contains("KEY_LEFTALT 1"), "\(keys)")
        XCTAssertEqual(status?.state, .running)
    }

    // The page takes the display's place and the keyboard; the resume gives the display its focus back.
    func testPausesAndResumesFromThePage() {
        capture()
        toolbarButton("Pause").click()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .paused })
        XCTAssertEqual(status?.detail, PauseReason.person.description)
        XCTAssertTrue(page.waitForExistence(timeout: 5))
        XCTAssertTrue(page.staticTexts["Paused"].exists)
        XCTAssertFalse(display.exists, "the page is in the display's place")
        XCTAssertTrue(showsSubtitle("Paused"))
        let resume = pageButton("resume")
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        resume.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .running })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.isCaptured }, "the display has the focus again")
    }

    // Return presses Resume, the page's default button, as it does with Full Keyboard Access (fixes B-D07).
    func testReturnResumesFromThePage() {
        capture()
        toolbarButton("Pause").click()
        XCTAssertTrue(pageButton("resume").waitForExistence(timeout: 10))

        worker.typeKey(.return, modifierFlags: [])

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .running })
        XCTAssertFalse(page.exists)
    }

    // While the window holds the keyboard its subtitle says how to release it, which full screen keeps on screen.
    func testTheSubtitleSaysHowToReleaseWhileCaptured() {
        capture()
        XCTAssertTrue(showsSubtitle("Press ⌃⌥ to release the keyboard"))

        releaseWithTheChord()

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.window.title == self.machineName })
    }

    // The page is window content: the window's capture shows it while the machine is paused, and the guest's test
    // pattern again after the resume, each at the display's 1024 x 768.
    func testAPausedMachinesScreenshotShowsItsPage() throws {
        capture()
        let guest = try screenshot("before")
        let background = Self.channels(guest, 100, 600)
        let marker = Self.channels(guest, 250, 150)
        XCTAssertEqual(background.count, 3)
        XCTAssertGreaterThan(background.last ?? 0, (background.first ?? 255) + 32, "the pattern's blue: \(background)")
        XCTAssertFalse(Self.near(marker, background, within: 40), "the pattern's yellow square: \(marker)")
        toolbarButton("Pause").click()
        XCTAssertTrue(page.waitForExistence(timeout: 10))

        let paused = try screenshot("paused")

        // The page's window background, one grey in the corners and where the pattern was, around its symbol; a
        // desktop picture's tint stays well inside the pattern's blue.
        let corners = [(4, 4), (1019, 4), (4, 763), (1019, 763), (100, 600), (250, 150)].map {
            Self.channels(paused, $0.0, $0.1)
        }
        for corner in corners {
            XCTAssertTrue(Self.near(corner, corners[0], within: 4), "\(corners)")
            XCTAssertLessThanOrEqual(
                (corner.max() ?? 255) - (corner.min() ?? 0), 16, "grey, not the guest's: \(corner)")
        }
        let drawn = stride(from: 200, to: 568, by: 2).contains {
            !Self.near(Self.channels(paused, 512, $0), corners[0], within: 40)
        }
        XCTAssertTrue(drawn, "the page's symbol, title and Resume down the middle")

        pageButton("resume").click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .running })
        XCTAssertFalse(page.exists)
        let resumed = try screenshot("resumed")
        XCTAssertTrue(Self.near(Self.channels(resumed, 100, 600), background, within: 8))
        XCTAssertTrue(Self.near(Self.channels(resumed, 250, 150), marker, within: 8))
    }

    func screenshot(_ name: String) throws -> NSBitmapImageRep {
        let file = work.appending(path: "\(name).png")
        try UITestSupport.osmates("vm", "screenshot", spec.id.description, "--output", file.path)
        let image = try XCTUnwrap(NSBitmapImageRep(data: Data(contentsOf: file)), "\(name).png decodes")
        XCTAssertEqual(image.pixelsWide, 1024, name)
        XCTAssertEqual(image.pixelsHigh, 768, name)
        return image
    }
}

// The Mac's sleep, which the Debug worker's TestHostSleep default feigns for the machine (ADR-0109): the window says
// why, and its Resume ends the hold.
final class VirtualizationHostSleepWindowUITests: TestGuestWindowUITestCase {
    static let feigned = (domain: "com.osmates.OSMates.Worker", key: "TestHostSleep")

    func testResumesAPauseForTheMacsSleepFromTheWindow() throws {
        restoresDefault(Self.feigned.domain, Self.feigned.key)
        try UITestSupport.run(
            URL(filePath: "/usr/bin/defaults"),
            ["write", Self.feigned.domain, Self.feigned.key, "-dict-add", spec.id.description, "asleep"])

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .paused })
        XCTAssertEqual(status?.detail, PauseReason.hostAsleep.description)
        XCTAssertTrue(showsSubtitle("Paused: the Mac is asleep"))
        XCTAssertTrue(
            page.staticTexts["The Mac is asleep. It continues by itself once the Mac is awake."].waitForExistence(
                timeout: 5))
        let resume = pageButton("resume")
        XCTAssertTrue(resume.waitForExistence(timeout: 5))
        resume.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .running })
    }
}

// A machine paused before its volume filled, which a raised reserve stands in for (ADR-0073): the window says so and
// leaves Shut Down on, since the guest shuts down on the room it kept.
final class VirtualizationRoomWindowUITests: MachineWindowUITestCase {
    static let reserve = (domain: "com.osmates.OSMates.Worker", key: "TestVolumeReserve")

    func testShowsAPauseForRoom() throws {
        let guest = try XCTUnwrap(
            ProcessInfo.processInfo.environment["OSMATES_TEST_GUEST"].flatMap { $0.isEmpty ? nil : URL(filePath: $0) },
            "make uitest names the test guest in OSMATES_TEST_GUEST")
        // The watch reads the volumes of a machine's writable files.
        let data = work.appending(path: "data.img")
        FileManager.default.createFile(atPath: data.path, contents: nil)
        try FileHandle(forWritingTo: data).truncate(atOffset: 64 << 20)
        try start(
            VirtualMachineSpec(
                name: UITestSupport.uniqueName("uiroom"), cpuCount: 1, memorySize: 512 << 20,
                boot: .linuxKernel(
                    LinuxKernelBoot(
                        kernel: guest.appending(path: "Image"),
                        initialRamdisk: guest.appending(path: "initramfs.cpio.gz"),
                        commandLine: "console=hvc0")),
                disks: [DiskSpec(image: data)], display: DisplaySpec(width: 1024, height: 768),
                serialConsoleLog: work.appending(path: "console.log")))
        var volume = statfs()
        XCTAssertEqual(statfs(work.path, &volume), 0)
        let reserve = volume.f_bavail * UInt64(volume.f_bsize) + (50 << 30)
        restoresDefault(Self.reserve.domain, Self.reserve.key)
        try UITestSupport.run(
            URL(filePath: "/usr/bin/defaults"),
            ["write", Self.reserve.domain, Self.reserve.key, "-dict-add", spec.id.description, "\(reserve)"])

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .paused })
        XCTAssertTrue(showsSubtitle("Paused: the Mac’s disk is nearly full"))
        let detail = page.staticTexts.matching(
            UITestSupport.texts("CONTAINS", "Finder’s figure also counts purgeable space."))
        XCTAssertTrue(detail.firstMatch.waitForExistence(timeout: 5))
        XCTAssertFalse(pageButton("resume").exists, "the person cannot lift it")
        let machine = openMachineMenu()
        XCTAssertTrue(machine.menuItems["Shut Down"].isEnabled)
        XCTAssertFalse(machine.menuItems["Take Snapshot…"].isEnabled)
        worker.typeKey(.escape, modifierFlags: [])
    }
}

// The engine's firmware shell, which has no agent, ignores the power button and echoes what it is typed.
class EngineWindowUITestCase: MachineWindowUITestCase {
    // Where the machine saves its memory to suspend, in the test's folder; none by default.
    var suspensionPlace: URL? { nil }

    override func setUp() async throws {
        try await super.setUp()
        try await startFirmware(suspension: suspensionPlace)
    }
}

final class EngineWindowUITests: EngineWindowUITestCase {
    // The worker's About OSMates shows the library's panel without credits (ADR-0092).
    func testAboutPanelSaysBeta() throws {
        let version = try XCTUnwrap(UITestSupport.appBundle).releaseVersion
        worker.menuBars.menuBarItems.element(boundBy: 1).click()
        worker.menuBars.menuItems["About OSMates"].click()

        XCTAssertTrue(worker.staticTexts[try UITestSupport.aboutVersion()].waitForExistence(timeout: 5))
        XCTAssertTrue(worker.staticTexts["OSMates"].exists)
        XCTAssertFalse(worker.staticTexts["OSMatesWorker"].exists)
        XCTAssertFalse(worker.staticTexts.matching(UITestSupport.texts("CONTAINS", "(\(version))")).firstMatch.exists)
        XCTAssertTrue(worker.staticTexts["Copyright © 2026 Ngo Quoc Dat. Released under the MIT License."].exists)
        worker.typeKey("w", modifierFlags: .command)
    }

    // AX does not expose the toolbar Sound symbol's description: the owner's to look at (ADR-0099).
    func testSoundMenuMutesTheMachine() throws {
        func muted() -> Bool? {
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .iso8601
            return (try? UITestSupport.osmates("vm", "info", spec.id.description, "--json")).flatMap {
                try? decoder.decode(MachineInfo.self, from: Data($0.utf8))
            }?.sound?.settings.muted
        }
        func openMute() -> XCUIElement {
            let machine = openMachineMenu()
            machine.menuItems["Sound"].hover()
            let mute = machine.menuItems["machine.sound.mute"]
            XCTAssertTrue(mute.waitForExistence(timeout: 5))
            return mute
        }
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { muted() == true }, "a spec file without sound is quiet")
        showToolbar()
        XCTAssertTrue(window.toolbars.descendants(matching: .any)["Sound"].firstMatch.exists)
        var mute = openMute()
        XCTAssertEqual(mute.value as? Int, 1, "Mute is checked")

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

    func testTypesIntoTheShellAfterAClick() {
        capture()

        display.typeText("echo ui03-typed\n")

        expectConsole("\nui03-typed")
    }

    func testReleasesTheKeyboardWithControlOption() {
        capture()
        releaseWithTheChord()

        display.typeText("echo ui03-released\n")
        Thread.sleep(forTimeInterval: 2)

        XCTAssertFalse(console.contains("ui03-released"))
        worker.typeKey("m", modifierFlags: .command)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { !self.window.isHittable }, "⌘M is the Mac's once released")
    }

    func testPausesAndResumesFromTheToolbar() {
        capture()
        toolbarButton("Pause").click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .paused })

        let refused = (try? UITestSupport.osmates("vm", "type", spec.id.description, "echo ui03-held\n")) == nil
        XCTAssertTrue(refused, "an agent's input is refused while paused")
        toolbarButton("Resume").click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .running })
        capture()
        display.typeText("echo ui03-resumed\n")
        expectConsole("\nui03-resumed")
        XCTAssertFalse(console.contains("ui03-held"))
    }

    // The firmware ignores the power button: the machine runs on, says so, and still takes keys; Force Stop asks.
    func testAShutDownTheFirmwareIgnoresKeepsTheMachineUsable() {
        toolbarButton("Shut Down").click()
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { self.status?.detail == "The guest was asked to shut down." })
        XCTAssertEqual(status?.state, .running)
        capture()
        display.typeText("echo ui03-still\n")
        expectConsole("\nui03-still")

        chooseMachineMenu("Force Stop…")
        let force = window.sheets.buttons["Force Stop"]
        XCTAssertTrue(force.waitForExistence(timeout: 5))
        force.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { self.status?.state == .stopped })
    }

    // The window stays with Start; the machine starts in a new worker, whose window opens where this one was, moved
    // and resized, and holds the keyboard.
    func testForceStopsAndStartsAgainInTheSameFrame() throws {
        let old = try XCTUnwrap(status?.workerProcessIdentifier)
        // The title bar between the window's buttons and its title.
        let titleBar = window.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: 76, dy: 10))
        titleBar.press(forDuration: 0.2, thenDragTo: titleBar.withOffset(CGVector(dx: 80, dy: 60)))
        let corner = window.coordinate(withNormalizedOffset: CGVector(dx: 1, dy: 1)).withOffset(
            CGVector(dx: -2, dy: -2))
        corner.press(forDuration: 0.2, thenDragTo: corner.withOffset(CGVector(dx: 48, dy: 32)))
        Thread.sleep(forTimeInterval: 2)
        let frame = window.frame
        chooseMachineMenu("Force Stop…")
        window.sheets.buttons["Force Stop"].click()
        let start = pageButton("start")
        XCTAssertTrue(start.waitForExistence(timeout: 30))
        XCTAssertEqual(status?.state, .stopped)
        XCTAssertTrue(page.staticTexts["“\(machineName)” Is Stopped"].exists)
        XCTAssertTrue(showsSubtitle("Stopped"))

        start.click()

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 60) {
                self.status?.state == .running && self.status?.workerProcessIdentifier != old
            })
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { NSRunningApplication(processIdentifier: old) == nil })
        let new = try XCTUnwrap(status?.workerProcessIdentifier)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { !UITestSupport.windowsOnScreen(of: new).isEmpty })
        let opened = try XCTUnwrap(UITestSupport.windowsOnScreen(of: new).first)
        XCTAssertEqual(opened.origin.x, frame.origin.x, accuracy: 1)
        XCTAssertEqual(opened.origin.y, frame.origin.y, accuracy: 1)
        XCTAssertEqual(opened.size, frame.size)
        XCTAssertEqual(UITestSupport.frontmostProcess(), new, "the old window handed the person over")
        // The proxy stays bound to the worker that ended.
        worker = XCUIApplication(url: Self.workerApp)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.isCaptured })
        XCTAssertEqual(UITestSupport.activationsWithoutThePerson(of: machineName), [], "osmatesd showed it first")
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 60) { self.console.hasSuffix("Shell> ") })
    }

    // Full screen is the owner's to check by hand: no test puts a window in full screen. The item turns the person's
    // saved setting over, whatever it was; FullScreenToolbarPreferenceTests has it on by default.
    func testViewMenuTurnsAlwaysShowToolbarInFullScreenOver() throws {
        restoresDefault(Self.workerBundle, FullScreenToolbarPreference.key)
        let view = worker.menuBars.menuBarItems["View"]
        view.click()
        let item = view.menuItems["Always Show Toolbar in Full Screen"]
        XCTAssertTrue(item.waitForExistence(timeout: 5))
        let saved = try XCTUnwrap(item.value as? Int)

        item.click()

        view.click()
        XCTAssertEqual(view.menuItems["Always Show Toolbar in Full Screen"].value as? Int, 1 - saved)
        worker.typeKey(.escape, modifierFlags: [])
    }
}

// ADR-0152: Machine > Insert Disc… opens an Open panel on the window, the disc goes in while the machine runs, and
// Eject “name” takes it out; the firmware holds no disc, so the eject is at once.
final class EngineDiscWindowUITests: MachineWindowUITestCase {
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

        chooseMachineMenu("Insert Disc…")
        try UITestSupport.choose(image, in: worker)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 20) { self.disc()?.lastPathComponent == image.lastPathComponent },
            "vm info's disc is \(disc()?.path ?? "none"), the window says "
                + "\(window.sheets.staticTexts.allElementsBoundByIndex.map(UITestSupport.text(of:)))")

        var machine = openMachineMenu()
        XCTAssertTrue(machine.menuItems["Change Disc…"].exists)
        let eject = machine.menuItems["Eject “\(image.lastPathComponent)”"]
        XCTAssertTrue(eject.exists && eject.isEnabled)
        eject.click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 20) { self.disc() == nil })
        machine = openMachineMenu()
        XCTAssertTrue(machine.menuItems["Insert Disc…"].exists)
        XCTAssertFalse(machine.menuItems["Eject"].isEnabled, "nothing to eject")
        worker.typeKey(.escape, modifierFlags: [])
    }
}
