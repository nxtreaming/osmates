import AppKit
import ApplicationServices
import XCTest

// A machine window opened by the CLI, a test or an agent takes no keys until the person uses it (ADR-0074).
// The library is active when the test guest starts. HID clicks, keys and ⌘Tab simulate a mouse and keyboard,
// so the test runner needs Accessibility permission.
final class BackgroundWindowUITests: TestGuestWindowUITestCase {
    var library: XCUIApplication!

    static let s: CGKeyCode = 0x01
    static let w: CGKeyCode = 0x0D
    static let a: CGKeyCode = 0x00
    static let b: CGKeyCode = 0x0B
    static let returnKey: CGKeyCode = 0x24

    override func setUp() async throws {
        try XCTSkipUnless(AXIsProcessTrusted(), UITestSupport.notTrusted)
        library = UITestSupport.launch()
        let search = library.searchFields.firstMatch
        try UITestSupport.require(search.waitForExistence(timeout: 30), "the library's search field")
        search.click()
        try await super.setUp()
    }

    override func tearDown() async throws {
        try await super.tearDown()
        library?.terminate()
    }

    var libraryIsInUse: Bool {
        NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.osmates.OSMates"
    }

    var displayCentre: CGPoint {
        CGPoint(x: display.frame.midX, y: display.frame.midY)
    }

    // What the worker tells VoiceOver each time it becomes active before the person came to its window (ADR-0074). The
    // subtitle says Click to type only while no status comes first, and the test guest's No Network does.
    var clickToType: String {
        "Click in the window to type in “\(machineName)”."
    }

    func type(_ codes: CGKeyCode...) {
        for code in codes {
            KeyboardShortcutsUITests.post(code, down: true, flags: [])
            KeyboardShortcutsUITests.post(code, down: false, flags: [])
        }
    }

    func closeWithCommandW() {
        KeyboardShortcutsUITests.chord(KeyboardShortcutsUITests.command, .maskCommand, Self.w)
        Thread.sleep(forTimeInterval: 1)
    }

    // The library opens centred as the worker's window does, and its key window is in front of every other: it moves
    // right of the display's centre, so that a click there lands on the worker's window. False, with a failure, when
    // another window is still on top there.
    func clearTheDisplaysCentre(for worker: pid_t) throws -> Bool {
        let app = try XCTUnwrap(
            NSRunningApplication.runningApplications(withBundleIdentifier: "com.osmates.OSMates").first)
        let origin = CGPoint(x: displayCentre.x + 40, y: library.windows.firstMatch.frame.minY)
        XCTAssertEqual(UITestSupport.moveWindows(of: app.processIdentifier, to: origin), .success)
        let onTop = UITestSupport.waitUntil(timeout: 2) {
            UITestSupport.process(atTopOf: self.displayCentre) == worker
        }
        XCTAssertTrue(
            onTop,
            "setup: the window at the display's centre is process \(UITestSupport.process(atTopOf: displayCentre) ?? 0)'s"
        )
        return onTop
    }

    // Passes on main too: the start itself takes nothing from the app in use.
    func testACLIStartLeavesTheAppInUseItsKeys() {
        let mark = console.count

        type(Self.a, Self.b)

        XCTAssertTrue(libraryIsInUse)
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { self.library.searchFields.firstMatch.value as? String == "ab" })
        Thread.sleep(forTimeInterval: 2)
        XCTAssertFalse(events(since: mark).contains { $0.hasPrefix("KEY_") }, "\(events(since: mark))")
    }

    // Fails on main, where the click that makes the window key leaves its display holding the keyboard.
    func testAStrayClickDoesNotCapture() throws {
        let process = try XCTUnwrap(status?.workerProcessIdentifier)
        guard try clearTheDisplaysCentre(for: process) else { return }
        XCTAssertTrue(libraryIsInUse)
        let mark = console.count

        UITestSupport.click(at: displayCentre)
        type(Self.s, Self.s, Self.s)
        closeWithCommandW()

        XCTAssertEqual(UITestSupport.frontmostProcess(), process)
        XCTAssertFalse(isCaptured, "\(displayValue ?? "no value")")
        let reached = events(since: mark).filter { $0.hasPrefix("KEY_") || $0.hasPrefix("BTN_LEFT") }
        XCTAssertEqual(reached, [], "neither the keys nor the click reached the guest")
        XCTAssertFalse(UITestSupport.windowsOnScreen(of: process).isEmpty, "⌘W went nowhere")
        XCTAssertTrue(
            UITestSupport.activationsWithoutThePerson(of: machineName).contains { $0.hasSuffix("com.osmates.OSMates") },
            "\(UITestSupport.activationsWithoutThePerson(of: machineName))")

        let captured = console.count
        UITestSupport.click(at: displayCentre)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.isCaptured })
        type(Self.a)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.events(since: captured).contains("KEY_A 0") })
    }

    // Fails on main, where any activation of the worker hands its display the keyboard.
    func testCommandTabTakesNoKeys() throws {
        let process = try XCTUnwrap(status?.workerProcessIdentifier)
        let announcements = try Announcements(of: process)
        worker.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { UITestSupport.frontmostProcess() == process })
        XCTAssertFalse(isCaptured)
        XCTAssertTrue(
            announcements.waitFor(clickToType), "the window says how to type in it: \(announcements.heard)")
        library.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.libraryIsInUse })
        let mark = console.count
        let said = announcements.heard.count

        // ⌘Tab goes to the app used before the library: the worker, which the test activated just before it.
        KeyboardShortcutsUITests.chord(KeyboardShortcutsUITests.command, .maskCommand, KeyboardShortcutsUITests.tab)

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 5) { UITestSupport.frontmostProcess() == process },
            "⌘Tab brought \(NSWorkspace.shared.frontmostApplication?.localizedName ?? "nothing") forward, not the "
                + "worker \(process); the windows on screen, front to back: \(UITestSupport.windowOrder())")
        XCTAssertFalse(isCaptured, "\(displayValue ?? "no value")")
        XCTAssertTrue(announcements.waitFor(clickToType, since: said), "\(announcements.heard)")
        type(Self.s, Self.a)
        closeWithCommandW()
        XCTAssertFalse(events(since: mark).contains { $0.hasPrefix("KEY_") }, "\(events(since: mark))")
        XCTAssertFalse(UITestSupport.windowsOnScreen(of: process).isEmpty, "⌘W went nowhere")
        XCTAssertGreaterThanOrEqual(UITestSupport.activationsWithoutThePerson(of: machineName).count, 2)
    }

    // A machine paused before the person came to its window: the library's Show Window leaves the page its keys, so
    // that Return resumes, and the display takes the keyboard with the resume (ADR-0048).
    func testShowWindowOnAPausedMachineLeavesThePageItsKeys() throws {
        let process = try XCTUnwrap(status?.workerProcessIdentifier)
        try UITestSupport.osmates("vm", "pause", spec.id.description)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { self.status?.state == .paused })
        XCTAssertTrue(page.waitForExistence(timeout: 5))
        let row = library.row(machineName)
        XCTAssertTrue(row.waitForExistence(timeout: 10), "the library lists the running spec file's machine")
        row.click()
        let menu = library.menuBars.menuBarItems["Machine"]
        menu.click()
        menu.menuItems["Show Window"].click()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.frontmostProcess() == process })
        XCTAssertTrue(pageButton("resume").waitForExistence(timeout: 5))

        type(Self.returnKey)

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 10) { self.status?.state == .running },
            "Return reached the page, not the hidden display")
        XCTAssertFalse(page.exists)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 5) { self.isCaptured }, "\(displayValue ?? "no value")")
    }
}

// What a process asks VoiceOver to say, heard as any assistive app hears it, so the runner needs Accessibility. The
// main run loop delivers it, which `waitFor` turns while it waits.
final class Announcements {
    private(set) var heard: [String] = []
    private var observer: AXObserver?

    init(of process: pid_t) throws {
        var created: AXObserver?
        let callback: AXObserverCallbackWithInfo = { _, _, _, info, context in
            guard let context, let text = (info as NSDictionary)[kAXAnnouncementKey] as? String else { return }
            Unmanaged<Announcements>.fromOpaque(context).takeUnretainedValue().heard.append(text)
        }
        let made = AXObserverCreateWithInfoCallback(process, callback, &created)
        let observer = try XCTUnwrap(created, "no accessibility observer of process \(process): \(made.rawValue)")
        self.observer = observer
        let added = AXObserverAddNotification(
            observer, AXUIElementCreateApplication(process), kAXAnnouncementRequestedNotification as CFString,
            Unmanaged.passUnretained(self).toOpaque())
        try UITestSupport.require(added == .success, "process \(process)'s announcements: \(added.rawValue)")
        CFRunLoopAddSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
    }

    deinit {
        if let observer {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), AXObserverGetRunLoopSource(observer), .defaultMode)
        }
    }

    // `text` among the announcements after the first `mark`.
    func waitFor(_ text: String, since mark: Int = 0, timeout: TimeInterval = 5) -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        while !heard.dropFirst(mark).contains(text), Date.now < deadline {
            _ = CFRunLoopRunInMode(.defaultMode, 0.1, true)
        }
        return heard.dropFirst(mark).contains(text)
    }
}
