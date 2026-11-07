import AppKit
import OSMatesDomain
import XCTest

// osmatesd's notices as the app posts, skips and withdraws them, replayed from a fixture in place of osmatesd and read
// from the app's notice log rather than from Notification Center (ADR-0110 point 17). Titles are in sentence case
// (ADR-0155 point 16). Needs OSMates allowed to notify and no Focus while it runs.
final class NotificationsUITests: UITestCase {
    // As TestNoticeFixture reads it.
    struct Step: Encodable {
        var after: Double = 0.5
        var waitsFor: String?
        var notice: Notice?
        var withdraw: NoticeID?
        var respond: Response?
    }

    struct Response: Encodable {
        var id: NoticeID
        var action: String?
    }

    // As NoticeLog writes it.
    struct Line: Decodable {
        struct Action: Decodable {
            var identifier: String
            var title: String
            var foreground: Bool
        }

        var event: String
        var id: String
        var category: String?
        var thread: String?
        var title: String?
        var body: String?
        var level: String?
        var sound: Bool?
        var actions: [Action]?
        var active: Bool
        var hidden: Bool
    }

    private var app: XCUIApplication!
    private var made: [String] = []
    private var work: URL!

    override func setUp() async throws {
        work = FileManager.default.temporaryDirectory.appending(
            path: "osmates-notifications-\(UUID().uuidString)", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        await app?.terminate()
        for name in made {
            UITestSupport.remove(name)
        }
        try? FileManager.default.removeItem(at: work)
    }

    private var log: URL { work.appending(path: "notices.jsonl") }

    private func gate(_ name: String) -> String { work.appending(path: name).path }

    private func open(_ name: String) throws {
        try Data().write(to: URL(filePath: gate(name)))
    }

    // The app with the fixture in place of osmatesd, through the argument domain, which writes no defaults.
    @MainActor
    private func launch(_ steps: [Step]) throws {
        let fixture = work.appending(path: "fixture.json")
        try JSONEncoder().encode(steps).write(to: fixture)
        app = UITestSupport.application()
        app.launchArguments += ["-TestNoticeFixture", fixture.path, "-TestNoticeLog", log.path]
        app.launch()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 30))
    }

    private var lines: [Line] {
        guard let text = try? String(contentsOf: log, encoding: .utf8) else { return [] }
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Line.self, from: Data($0.utf8)) }
    }

    private func line(_ event: String, _ id: NoticeID, timeout: TimeInterval = 20) -> Line? {
        _ = UITestSupport.waitUntil(timeout: timeout) { lines.contains { $0.event == event && $0.id == id.rawValue } }
        return lines.first { $0.event == event && $0.id == id.rawValue }
    }

    @MainActor
    private func machine(running: Bool = false) throws -> (name: String, id: VirtualMachineID) {
        let name = UITestSupport.uniqueName("note")
        made.append(name)
        try UITestSupport.createMachine(name, display: true)
        if running {
            try UITestSupport.osmates("vm", "start", name)
        }
        let status = try XCTUnwrap(UITestSupport.status(of: name))
        return (name, status.id)
    }

    @MainActor
    private func bringFinderForward() {
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        finder.activate()
        XCTAssertTrue(finder.wait(for: .runningForeground, timeout: 5))
    }

    // What the system does when the person clicks a notification or a foreground action: the fixture's response does
    // not come from Notification Center.
    @MainActor
    private func activateAsAClickDoes() {
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
    }

    private static func notice(_ id: NoticeID, _ subject: NoticeSubject) -> Notice {
        Notice(id: id, sequence: 0, subject: subject)
    }

    // The library in front: a ready or stopped creation is skipped and the volume posts. Finder in front: a ready
    // machine posts in its machine's thread, at the active level, with Start alone.
    @MainActor
    func testANoticeShowsOnlyWhenNobodyLooks() throws {
        let (name, id) = try machine()
        let other = VirtualMachineID()
        try launch([
            Step(
                waitsFor: gate("launched"),
                notice: Self.notice(.ready(other), .ready(machine: other, name: "other", kind: .installed(.windows)))),
            Step(
                notice: Self.notice(
                    .creation(other),
                    .creationStopped(machine: other, name: "other", explanation: Explanation(problem: "It stopped.")))),
            Step(notice: Self.notice(.room, .roomRunningLow(volume: "Macintosh HD", free: 12 << 30))),
            Step(
                waitsFor: gate("finder"),
                notice: Self.notice(.ready(id), .ready(machine: id, name: name, kind: .installed(.macOS)))),
        ])
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10))
        try open("launched")

        XCTAssertNotNil(line("skip", .ready(other)))
        XCTAssertNotNil(line("skip", .creation(other)))
        let room = try XCTUnwrap(line("post", .room))
        XCTAssertTrue(room.active && room.sound == true && room.thread == "volume")
        bringFinderForward()
        try open("finder")

        let ready = try XCTUnwrap(line("post", .ready(id)))
        XCTAssertEqual(ready.title, "\(name) is ready")
        XCTAssertEqual(ready.thread, "machine-\(id)")
        XCTAssertEqual(ready.level, "active")
        XCTAssertEqual(ready.category, "notice.start")
        XCTAssertEqual(ready.actions?.map(\.identifier), ["start"])
        XCTAssertEqual(ready.actions?.first?.foreground, true)
        XCTAssertFalse(ready.active)
    }

    // A hang is skipped while the machine's window is in front and posts once it is not; osmatesd's withdrawal removes
    // it.
    @MainActor
    func testAHangOfTheWindowInFrontIsNotPosted() throws {
        let (name, id) = try machine(running: true)
        let worker = try XCTUnwrap(UITestSupport.status(of: name)?.workerProcessIdentifier)
        let hang = NoticeSubject.notResponding(machine: id, name: name, hasDisplay: true, worker: worker)
        let later = NoticeID(rawValue: "hang-\(VirtualMachineID())")
        try launch([
            Step(waitsFor: gate("window"), notice: Self.notice(.hang(id), hang)),
            Step(waitsFor: gate("finder"), notice: Self.notice(later, hang)),
            Step(waitsFor: gate("withdraw"), withdraw: later),
        ])
        // The worker's proxy acts on any instance: no other machine runs while this test does.
        let window = XCUIApplication(
            url: UITestSupport.products.appending(path: "OSMates.app/Contents/Helpers/OSMatesWorker.app"))
        window.activate()
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 10) { UITestSupport.frontmostProcess() == worker })
        try open("window")
        XCTAssertNotNil(line("skip", .hang(id)))

        bringFinderForward()
        try open("finder")
        let posted = try XCTUnwrap(line("post", later))
        XCTAssertEqual(posted.title, "\(name) isn’t responding")
        XCTAssertEqual(posted.actions?.isEmpty, true)
        try open("withdraw")
        XCTAssertNotNil(line("withdraw", later))
    }

    // Resume, Delete and the page: Delete stays in the app.
    @MainActor
    func testOnlyNondestructiveLibraryActionsShow() throws {
        let id = VirtualMachineID()
        var explanation = Explanation(problem: "Windows Setup stopped.")
        explanation.actions = [
            .resumeCreation(name: "win11", file: nil), .delete(name: "win11"), .openPage(.windowsArm64Download),
        ]
        try launch([
            Step(
                waitsFor: gate("finder"),
                notice: Self.notice(
                    .creation(id), .creationStopped(machine: id, name: "win11", explanation: explanation)))
        ])
        bringFinderForward()
        try open("finder")

        let stopped = try XCTUnwrap(line("post", .creation(id)))
        XCTAssertEqual(stopped.title, "Creating win11 stopped")
        XCTAssertEqual(stopped.category, "notice.resume.page")
        XCTAssertEqual(stopped.actions?.map(\.title), ["Resume", "Open Download Page"])
        XCTAssertEqual(stopped.actions?.map(\.foreground), [false, false])
    }

    // Start on a ready notice starts the machine and brings its window forward; a click on a hang shows the window.
    @MainActor
    func testStartFromANoticeStartsTheMachineAndAClickShowsIt() throws {
        let (name, id) = try machine()
        try launch([
            Step(
                waitsFor: gate("finder"),
                notice: Self.notice(.ready(id), .ready(machine: id, name: name, kind: .downloaded))),
            Step(waitsFor: gate("start"), respond: Response(id: .ready(id), action: "start")),
        ])
        bringFinderForward()
        try open("finder")
        XCTAssertNotNil(line("post", .ready(id)))
        activateAsAClickDoes()
        try open("start")

        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: name)?.state == .running },
            "\(name) is \(UITestSupport.status(of: name).map { "\($0.state) \($0.detail ?? "")" } ?? "gone"); the app "
                + "says \(app.sheets.staticTexts.allElementsBoundByIndex.map(UITestSupport.text(of:)))")
        let worker = try XCTUnwrap(UITestSupport.status(of: name)?.workerProcessIdentifier)
        XCTAssertTrue(UITestSupport.waitUntil(timeout: 30) { UITestSupport.frontmostProcess() == worker })

        let hang = NoticeID(rawValue: "hang-\(VirtualMachineID())")
        // The worker stays in front after the app quits: the hang waits for Finder, the click for the post.
        let steps = [
            Step(
                waitsFor: gate("finder2"),
                notice: Self.notice(
                    hang, .notResponding(machine: id, name: name, hasDisplay: true, worker: worker))),
            Step(waitsFor: gate("click"), respond: Response(id: hang, action: nil)),
        ]
        app.terminate()
        try? FileManager.default.removeItem(at: log)
        try launch(steps)
        bringFinderForward()
        try open("finder2")
        XCTAssertNotNil(line("post", hang))
        activateAsAClickDoes()
        try open("click")
        XCTAssertTrue(
            UITestSupport.waitUntil(timeout: 30) { UITestSupport.frontmostProcess() == worker },
            "in front: \(UITestSupport.frontmostProcess().map(String.init) ?? "none"), the worker: \(worker)")
    }

    // A notice's action acts on the machine the notice is about by its ID, whatever name it was posted with (B-D31).
    @MainActor
    func testANoticesStartFindsItsMachineByID() throws {
        let (name, id) = try machine()
        try launch([
            Step(
                waitsFor: gate("finder"),
                notice: Self.notice(.ready(id), .ready(machine: id, name: "\(name)-renamed", kind: .downloaded))),
            Step(waitsFor: gate("start"), respond: Response(id: .ready(id), action: "start")),
        ])
        bringFinderForward()
        try open("finder")
        XCTAssertEqual(try XCTUnwrap(line("post", .ready(id))).title, "\(name)-renamed is ready")
        activateAsAClickDoes()
        try open("start")

        XCTAssertTrue(UITestSupport.waitUntil(timeout: 120) { UITestSupport.status(of: name)?.state == .running })
    }

    // Notification Center's windows are no API: the banner is looked for, and the test skips when none shows.
    @MainActor
    func testTheBannerShowsInNotificationCenter() throws {
        try launch([
            Step(
                waitsFor: gate("finder"),
                notice: Self.notice(.room, .roomRunningLow(volume: "Macintosh HD", free: 12 << 30)))
        ])
        bringFinderForward()
        try open("finder")
        XCTAssertNotNil(line("post", .room))

        let center = XCUIApplication(bundleIdentifier: "com.apple.notificationcenterui")
        let banner = center.staticTexts["Macintosh HD is almost full"]
        guard banner.waitForExistence(timeout: 10) else {
            throw XCTSkip("No banner showed within 10 seconds: OSMates may not be allowed to notify, or a Focus is on.")
        }
    }
}
