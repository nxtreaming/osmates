import AppKit
import ApplicationServices
import CoreGraphics
import OSMatesDomain
import OSMatesImages
import OSMatesPresentation
import OSMatesTesting
import XCTest
import os

// What the UI tests share. They run against the build beside them and the daemon `make uitest` registers from it,
// with the person's own library, so every machine they make has a name of its own and goes when they end. A worker
// is reached by its process identifier, never through an application proxy: every worker has one bundle identifier,
// windev's and macdev's too, and a proxy acts on any instance of it (ADR-0047).
enum UITestSupport {
    private final class Marker {}

    // OSMatesUITests-Runner.app/Contents/PlugIns/OSMatesUITests.xctest, in the build's products.
    static var products: URL {
        Bundle(for: Marker.self).bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
    }

    static var cli: URL {
        products.appending(path: "OSMates.app/Contents/Helpers/osmates")
    }

    static var appBundle: Bundle? {
        Bundle(url: products.appending(path: "OSMates.app"))
    }

    // What About in the library and in a machine's window says of the version (ADR-0092).
    static func aboutVersion() throws -> String {
        let app = try XCTUnwrap(appBundle)
        return app.releaseStage == .beta ? "Version \(app.releaseVersion) beta" : "Version \(app.releaseVersion)"
    }

    // The app past its welcome, through the argument domain, which writes nothing to the person's defaults;
    // OnboardingUITests and OpenedFileUITests' welcome and quarantine cases launch without it (ADR-0236). Restored
    // windows are off: after a quit with the library closed, the next launch showed none. The library starts with
    // nothing selected, whatever an earlier test left.
    @MainActor
    static func application() -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments += [
            "-\(WelcomeRecord.finishedKey)", "YES", "-ApplePersistenceIgnoreState", "YES", "-TestDropLog", dropLog.path,
            "-\(LibraryNavigation.selectionKey)", "", "-\(LibraryNavigation.machineViewKey)", "overview",
        ]
        return app
    }

    // Where the Debug apps this runner launches log each drop their views take.
    static let dropLog = FileManager.default.temporaryDirectory.appending(
        path: "osmates-drops-\(ProcessInfo.processInfo.processIdentifier).jsonl")

    @MainActor
    static func launch() -> XCUIApplication {
        let app = application()
        app.launch()
        return app
    }

    // The app with its menu bar extra on or off, through the argument domain, which writes nothing (ADR-0111).
    @MainActor
    static func launch(menuBarExtra: Bool) -> XCUIApplication {
        let app = application()
        app.launchArguments += ["-\(MenuBarPreference.key)", menuBarExtra ? "YES" : "NO"]
        app.launch()
        return app
    }

    // The app's only status item, whatever it reads as: its name is checked once, by MenuBarUITests' audit.
    @MainActor
    static func statusItem(of app: XCUIApplication) -> XCUIElement {
        app.statusItems.firstMatch
    }

    // The extra's menu, opened as a click on its status item does.
    @MainActor
    @discardableResult
    static func openMenuBarExtra(_ app: XCUIApplication) -> XCUIElement {
        let item = statusItem(of: app)
        XCTAssertTrue(item.waitForExistence(timeout: 5), statusItemHidden)
        item.click()
        return item
    }

    // System Settings > Menu Bar can hide the extra's status item (ADR-0111).
    static let statusItemHidden = "the status item did not show: is OSMates allowed in System Settings > Menu Bar?"

    // XCUIApplication's open(_:) launches the app again; this hands the URL to the running copy, as Open With does.
    @MainActor
    static func open(_ url: URL, file: StaticString = #filePath, line: UInt = #line) throws {
        let answered = XCTestExpectation(description: "macOS hands OSMates \(url)")
        let failure = OSAllocatedUnfairLock<String?>(initialState: nil)
        NSWorkspace.shared.open(
            [url], withApplicationAt: products.appending(path: "OSMates.app"),
            configuration: NSWorkspace.OpenConfiguration()
        ) { _, error in
            failure.withLock { $0 = error?.localizedDescription }
            answered.fulfill()
        }
        try require(
            XCTWaiter().wait(for: [answered], timeout: 30) == .completed,
            "macOS did not hand OSMates \(url) within 30 seconds", file: file, line: line)
        let error = failure.withLock { $0 }
        try require(error == nil, "macOS did not hand OSMates \(url): \(error ?? "")", file: file, line: line)
    }

    // Throws on failure, since async code runs with continueAfterFailure on (UITestCase).
    static func require(
        _ condition: Bool, _ message: @autoclosure () -> String = "", file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        _ = try XCTUnwrap(condition ? () : nil, message(), file: file, line: line)
    }

    // Moving a window or posting events at the HID level needs the runner trusted for Accessibility.
    static let notTrusted =
        "The test runner needs Accessibility: allow OSMatesUITests-Runner in Privacy & Security > Accessibility."

    // MARK: - The app as macOS exposes it

    // macOS puts a static text's string in its value; label stays empty.
    @MainActor
    static func text(of element: some XCUIElementAttributes) -> String {
        (element.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? element.label
    }

    // Only a static text's value is compared: a predicate's string operator throws on a switch's number.
    static func texts(_ comparison: String, _ words: String) -> NSPredicate {
        NSPredicate(
            format: "label \(comparison) %@ OR (elementType == %@ AND value \(comparison) %@)", words,
            NSNumber(value: XCUIElement.ElementType.staticText.rawValue), words)
    }

    // An element that reads `name`, or begins with it as a row combined with its version reads "name, version".
    static func named(_ name: String) -> NSPredicate {
        NSCompoundPredicate(orPredicateWithSubpredicates: [texts("==", name), texts("BEGINSWITH", "\(name), ")])
    }

    // A window titled `name`: macOS 27 reads a window's title and subtitle as one, "name – No Network".
    static func titled(_ name: String) -> NSPredicate {
        NSPredicate(format: "title == %@ OR title BEGINSWITH %@", name, "\(name) – ")
    }

    @MainActor
    static func machineWindow(_ name: String, of worker: XCUIApplication) -> XCUIElement {
        worker.windows.matching(titled(name)).firstMatch
    }

    // By the scene's identifier, since its title follows the selection.
    @MainActor
    static func library(of app: XCUIApplication) -> XCUIElement {
        let window = app.windows["library"]
        if !window.waitForExistence(timeout: 5) {
            app.typeKey("0", modifierFlags: .command)
            XCTAssertTrue(window.waitForExistence(timeout: 10), "Window > Library brings the library back")
        }
        return window
    }

    // By the destination's raw value: permissions, activity, recordings or apps.
    @MainActor
    static func sidebarRow(_ destination: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any)["library.sidebar.\(destination)"].firstMatch
    }

    // What the library and its destinations say while the background service is off or doesn't answer.
    static let unavailableTitles = ["Background Service Isn’t Responding", "Background Service Is Off"]

    // The phase and what qualifies it, which a machine's row reads after its name (ADR-0155).
    @MainActor
    static func status(ofRow row: XCUIElement) -> String {
        row.value as? String ?? ""
    }

    // A machine's Settings window, by the identifier its WindowGroup gives it, since its title follows the pane.
    @MainActor
    static func machineSettingsWindow(in app: XCUIApplication) -> XCUIElement {
        app.windows.matching(NSPredicate(format: "identifier BEGINSWITH %@", "machine-settings")).firstMatch
    }

    // XCTest probes hundreds of points around a control out of view, a minute each (ADR-0047 point 16).
    @MainActor
    static func reveal(
        _ element: XCUIElement, in container: XCUIElement, file: StaticString = #filePath, line: UInt = #line
    ) {
        for _ in 0..<15 {
            guard element.exists else {
                widestScrollView(in: container).scroll(byDeltaX: 0, deltaY: -120)
                continue
            }
            let form = scrollView(holding: element, in: container)
            let visible = form.frame
            let frame = element.frame
            if visible.contains(frame) {
                return
            }
            form.scroll(byDeltaX: 0, deltaY: frame.minY < visible.minY ? 120 : -120)
        }
        XCTAssertTrue(
            element.exists && scrollView(holding: element, in: container).frame.contains(element.frame),
            "\(element) is not in view", file: file, line: line)
    }

    // The first scroll view across the element's column: a detail's form, not the sidebar beside it.
    @MainActor
    private static func scrollView(holding element: XCUIElement, in container: XCUIElement) -> XCUIElement {
        let middle = element.frame.midX
        return container.scrollViews.allElementsBoundByIndex.first {
            $0.frame.minX <= middle && middle <= $0.frame.maxX
        }
            ?? widestScrollView(in: container)
    }

    // Before the element exists: a detail's form is wider than the sidebar beside it and than a list inside it.
    @MainActor
    private static func widestScrollView(in container: XCUIElement) -> XCUIElement {
        container.scrollViews.allElementsBoundByIndex.max { $0.frame.width < $1.frame.width }
            ?? container.scrollViews.firstMatch
    }

    static let defaults = URL(filePath: "/usr/bin/defaults")

    // CFPreferences keeps a saved toolbar configuration's numbers, which `defaults write` turns into strings.
    struct SavedDefault: Sendable {
        let domain: String
        let key: String
        private let saved: Data?

        init(domain: String, key: String) {
            self.domain = domain
            self.key = key
            CFPreferencesAppSynchronize(domain as CFString)
            saved = CFPreferencesCopyAppValue(key as CFString, domain as CFString).flatMap {
                try? PropertyListSerialization.data(fromPropertyList: $0, format: .binary, options: 0)
            }
        }

        var exists: Bool { saved != nil }

        func restore() {
            let value = saved.flatMap { try? PropertyListSerialization.propertyList(from: $0, format: nil) }
            CFPreferencesSetAppValue(key as CFString, value.map { $0 as AnyObject }, domain as CFString)
            CFPreferencesAppSynchronize(domain as CFString)
        }

        static func remove(domain: String, key: String) {
            CFPreferencesSetAppValue(key as CFString, nil, domain as CFString)
            CFPreferencesAppSynchronize(domain as CFString)
        }
    }

    // A Debug osmatesd's own defaults, which it reads at each start, clone and snapshot (ADR-0104 point 11).
    static let daemonDomain = "com.osmates.OSMates.Daemon"

    static func setDaemonDefault(_ key: String, _ value: Int) throws {
        try run(defaults, ["write", daemonDomain, key, "-int", String(value)])
    }

    static let appDomain = "com.osmates.OSMates"

    // A 4 KiB-plus ISO 9660 image with that volume label, made by hdiutil (ADR-0152).
    static func discImage(labelled label: String, in folder: URL) throws -> URL {
        let content = folder.appending(path: "\(label)-content", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: content, withIntermediateDirectories: true)
        try Data("\(label) hello\n".utf8).write(to: content.appending(path: "hello.txt"))
        let image = folder.appending(path: "\(label.lowercased()).iso")
        _ = try run(
            URL(filePath: "/usr/bin/hdiutil"),
            [
                "makehybrid", "-quiet", "-ov", "-iso", "-joliet", "-default-volume-name", label, "-o", image.path,
                content.path,
            ])
        return image
    }

    static func uniqueName(_ prefix: String = "ui") -> String {
        "\(prefix)-\(UUID().uuidString.prefix(8).lowercased())"
    }

    @discardableResult
    static func osmates(_ arguments: String..., input: String? = nil) throws -> String {
        try run(cli, arguments, input: input)
    }

    // A command that hangs is ended at `timeout`, so that it fails its test instead of holding up the run.
    @discardableResult
    static func run(
        _ executable: URL, _ arguments: [String], input: String? = nil, timeout: TimeInterval = commandTimeout
    ) throws -> String {
        let command = ([executable.lastPathComponent] + arguments).joined(separator: " ")
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        let output = Pipe()
        process.standardOutput = output
        // A file, not a second pipe: reading the output to its end would block while stderr's pipe fills.
        let errors = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).stderr")
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        let errorHandle = try FileHandle(forWritingTo: errors)
        defer {
            try? errorHandle.close()
            try? FileManager.default.removeItem(at: errors)
        }
        process.standardError = errorHandle
        let standardInput = Pipe()
        process.standardInput = standardInput
        let started = Date.now
        try process.run()
        let deadline = DispatchWorkItem { process.terminate() }
        DispatchQueue.global().asyncAfter(deadline: .now() + timeout, execute: deadline)
        defer { deadline.cancel() }
        if let input {
            standardInput.fileHandleForWriting.write(Data(input.utf8))
        }
        try standardInput.fileHandleForWriting.close()
        let data = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        if process.terminationReason == .uncaughtSignal, Date.now.timeIntervalSince(started) >= timeout {
            throw CommandFailure(command: command, reason: "did not end in \(Int(timeout)) seconds")
        }
        guard process.terminationStatus == 0 else {
            let message = String(decoding: (try? Data(contentsOf: errors)) ?? Data(), as: UTF8.self)
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let reason = "exited with \(process.terminationStatus)"
            throw CommandFailure(
                command: command, reason: message.isEmpty ? reason : "\(reason): \(message.suffix(2000))")
        }
        return String(decoding: data, as: UTF8.self)
    }

    static let commandTimeout: TimeInterval = 600

    struct CommandFailure: Error, CustomStringConvertible {
        var command: String
        var reason: String
        var description: String { "\(command) \(reason)" }
    }

    // A command the test looks at while it runs, and ends if it still runs; `errors` holds its stderr.
    static func start(_ arguments: [String]) throws -> (process: Process, errors: URL) {
        let errors = FileManager.default.temporaryDirectory.appending(path: "osmates-\(UUID().uuidString).stderr")
        FileManager.default.createFile(atPath: errors.path, contents: nil)
        let process = Process()
        process.executableURL = cli
        process.arguments = arguments
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: errors)
        try process.run()
        return (process, errors)
    }

    // The image's cache entries and partial downloads go, so that a creation downloads it again.
    static func forget(_ image: String) {
        let images = URL.cachesDirectory.appending(path: "OSMates/Images", directoryHint: .isDirectory)
        let entries = (try? FileManager.default.contentsOfDirectory(at: images, includingPropertiesForKeys: nil)) ?? []
        for entry in entries {
            let isPartial = entry.pathExtension == "download" && entry.lastPathComponent.hasPrefix("\(image)-")
            let record = (try? Data(contentsOf: entry.appending(path: "image.json"))).map {
                String(decoding: $0, as: UTF8.self)
            }
            if isPartial || record?.contains("\"image\":\"\(image)\"") == true {
                try? FileManager.default.removeItem(at: entry)
            }
        }
    }

    // A Debian machine made with the CLI, from the image cache once the first test has filled it.
    static func createMachine(_ name: String, display: Bool = false) throws {
        var arguments = ["vm", "create", name, "--memory", "1G", "--disk", "8G"]
        if display {
            arguments += ["--display", "1280x800"]
        }
        try run(cli, arguments)
    }

    // The engine's firmware without disks or a display, from a spec file in `work`: it runs its shell, and shows in
    // the library while it runs.
    static func startFirmwareMachine(_ name: String, in work: URL) async throws -> VirtualMachineSpec {
        let firmware = try await ImageCache(unpacker: .inThisProcess).firmware(.edk2)
        let variables = work.appending(path: "variables.fd")
        try FileManager.default.copyItem(at: firmware.variables, to: variables)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: variables.path)
        let spec = VirtualMachineSpec(
            name: name, cpuCount: 2, memorySize: 512 << 20,
            boot: .firmware(FirmwareBoot(code: firmware.code, variables: variables, processor: .standard)))
        let url = work.appending(path: "spec.json")
        try JSONEncoder().encode(spec).write(to: url)
        try osmates("vm", "start", url.path)
        return spec
    }

    static func listing() throws -> LibraryListing {
        let decoder = PublishedJSON.decoder()
        return try decoder.decode(LibraryListing.self, from: Data(osmates("vm", "list", "--json").utf8))
    }

    static func status(of name: String) -> VirtualMachineStatus? {
        try? listing().machines.first { $0.status.name == name }?.status
    }

    static func isDownloading(_ name: String) -> Bool {
        guard case .inProgress(.downloading, _)? = try? listing().creations.first(where: { $0.name == name })?.state
        else { return false }
        return true
    }

    // Stops a machine, waits for it, and deletes it or its creation.
    static func remove(_ name: String) {
        _ = try? osmates("vm", "stop", name)
        _ = waitUntil(timeout: 60) { status(of: name)?.state.isFinal ?? true }
        _ = try? osmates("vm", "delete", name)
    }

    static func waitUntil(timeout: TimeInterval, _ condition: () -> Bool) -> Bool {
        let deadline = Date.now.addingTimeInterval(timeout)
        while Date.now < deadline {
            if condition() { return true }
            Thread.sleep(forTimeInterval: 0.2)
        }
        return condition()
    }

    // NSWorkspace learns of a new app in front from a notification the main run loop delivers, and the runner's waits
    // sleep, so the loop first handles what is pending: after ⌘Tab it still named the library 5 seconds on.
    static func frontmostApplication() -> NSRunningApplication? {
        _ = CFRunLoopRunInMode(.defaultMode, 0, false)
        return NSWorkspace.shared.frontmostApplication
    }

    // The worker in front, and its windows on screen, from the window list's required keys, which need no Screen
    // Recording permission.
    static func frontmostProcess() -> pid_t? {
        frontmostApplication()?.processIdentifier
    }

    static func windowsOnScreen(of process: pid_t) -> [CGRect] {
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == process,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary
            else { return nil }
            return CGRect(dictionaryRepresentation: bounds)
        }
    }

    // The apps of the windows on screen, front to back, with their frames, for a failure that names what was in front.
    static func windowOrder() -> [String] {
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.compactMap { window in
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds)
            else { return nil }
            return "\(window[kCGWindowOwnerName as String] as? String ?? "?") \(frame)"
        }
    }

    // The window list goes from front to back; a menu or a status item is on a layer above windows.
    static func frontWindow(of process: pid_t) -> CGRect? {
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        return windows.lazy.compactMap { window in
            guard (window[kCGWindowOwnerPID as String] as? pid_t) == process,
                (window[kCGWindowLayer as String] as? Int) == 0,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary
            else { return nil }
            return CGRect(dictionaryRepresentation: bounds)
        }.first
    }

    // A click as a mouse sends it, at the HID level, on whatever window is at the point; the runner needs Accessibility
    // for it.
    static func click(at point: CGPoint) {
        let source = CGEventSource(stateID: .hidSystemState)
        for type in [CGEventType.leftMouseDown, .leftMouseUp] {
            CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)?
                .post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.05)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }

    // MARK: - The person's pointer at the HID level (ADR-0113)

    // A modifier's change as a keyboard sends it: a flags change, with what stays down.
    static func postModifier(_ code: CGKeyCode, isDown: Bool, flags: CGEventFlags) {
        let event = CGEvent(
            keyboardEventSource: CGEventSource(stateID: .hidSystemState), virtualKey: code, keyDown: isDown)
        event?.type = .flagsChanged
        event?.flags = flags
        event?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.05)
    }

    static func postControl(isDown: Bool) {
        postModifier(0x3B, isDown: isDown, flags: isDown ? .maskControl : [])
    }

    static func postClick(at point: CGPoint, flags: CGEventFlags = [], button: CGMouseButton = .left) {
        let source = CGEventSource(stateID: .hidSystemState)
        let types: [CGEventType] = button == .left ? [.leftMouseDown, .leftMouseUp] : [.rightMouseDown, .rightMouseUp]
        for type in types {
            let event = CGEvent(
                mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: button)
            event?.flags = flags
            event?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.05)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }

    // A trackpad's continuous scroll at `point`, points down for negative `points`, with its phases (began 1, changed
    // 2, ended 4), then the momentum that follows the fingers (begin 1, continue 2, end 3).
    static func postScroll(at point: CGPoint, points: [Int32], momentum: [Int32]) {
        let source = CGEventSource(stateID: .hidSystemState)
        let phases: [(Int32, Int64, Int64)] =
            points.enumerated().map { index, points in
                (points, index == 0 ? 1 : 2, 0)
            } + [(0, 4, 0)]
            + momentum.enumerated().map { index, points in
                (points, 0, index == 0 ? 1 : 2)
            } + [(0, 0, 3)]
        for (points, phase, momentumPhase) in phases {
            let event = CGEvent(
                scrollWheelEvent2Source: source, units: .pixel, wheelCount: 1, wheel1: points, wheel2: 0, wheel3: 0)
            event?.location = point
            event?.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
            event?.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
            event?.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentumPhase)
            event?.post(tap: .cghidEventTap)
            Thread.sleep(forTimeInterval: 0.016)
        }
        Thread.sleep(forTimeInterval: 0.3)
    }

    // A mouse wheel's lines, down for negative `lines`.
    static func postWheel(at point: CGPoint, lines: Int32) {
        let event = CGEvent(
            scrollWheelEvent2Source: CGEventSource(stateID: .hidSystemState), units: .line, wheelCount: 1,
            wheel1: lines, wheel2: 0, wheel3: 0)
        event?.location = point
        event?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.3)
    }

    // A move with its deltas, which a held pointer's events carry while their location stands still.
    static func postMove(deltaX: Int64, deltaY: Int64, at point: CGPoint) {
        let event = CGEvent(
            mouseEventSource: CGEventSource(stateID: .hidSystemState), mouseType: .mouseMoved,
            mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        event?.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        event?.post(tap: .cghidEventTap)
        Thread.sleep(forTimeInterval: 0.05)
    }

    // Where the Mac's pointer is, in the screen space XCUIElement frames use.
    static var pointerLocation: CGPoint? {
        CGEvent(source: nil)?.location
    }

    // A clone of the stopped Windows machine `source`, started, signed in and with the input recorder in its desktop;
    // returns the recorder's job. The test deletes the clone.
    static func windowsClone(of source: String, named name: String) throws -> String {
        try osmates("vm", "clone", source, name)
        try osmates("vm", "start", name, "--wait", "agent")
        try signIn(name)
        let script = FileManager.default.temporaryDirectory.appending(path: "\(name)-recorder.ps1")
        try Data(WindowsInputRecorder.script.utf8).write(to: script)
        defer { try? FileManager.default.removeItem(at: script) }
        try osmates("vm", "copy", script.path, "\(name):\(WindowsInputRecorder.path)")
        let started = try osmates(
            "vm", "exec", "--detach", name, "--desktop", "--", "powershell.exe", "-NoProfile", "-STA",
            "-ExecutionPolicy", "Bypass", "-File", WindowsInputRecorder.path, "-Log", WindowsInputRecorder.log)
        let job = try XCTUnwrap(started.firstMatch(of: /job-[0-9a-f]+/).map { String($0.output) }, started)
        try require(
            waitUntil(timeout: 60) {
                (try? osmates(
                    "vm", "exec", name, "--desktop", "--", "powershell.exe", "-NoProfile", "-Command",
                    "@(Get-Process powershell | ? MainWindowTitle -eq '\(WindowsInputRecorder.title)').Count"))?
                    .trimmingCharacters(in: .whitespacesAndNewlines) == "1"
            }, "the recorder's window")
        return job
    }

    // A sign-in sent before the login screen is up is lost, so it is tried six times, as the Windows suite tries it.
    static func signIn(_ name: String) throws {
        var last = ""
        for _ in 1...6 {
            do { last = try osmates("vm", "sign-in", name) } catch { last = "\(error)" }
            if last.split(whereSeparator: \.isNewline).contains(where: { $0.hasPrefix("Verified") }) { return }
            Thread.sleep(forTimeInterval: 10)
        }
        throw CommandFailure(command: "osmates vm sign-in \(name)", reason: last)
    }

    static func recordedInput(in name: String) -> [String] {
        ((try? osmates("vm", "exec", name, "--", "cmd.exe", "/c", "type \(WindowsInputRecorder.log)")) ?? "")
            .split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
    }

    // The process of the frontmost app window at a point on the screen.
    static func process(atTopOf point: CGPoint) -> pid_t? {
        let windows =
            CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID)
            as? [[String: Any]] ?? []
        let top = windows.first { window in
            guard (window[kCGWindowLayer as String] as? Int) == 0,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds)
            else { return false }
            return frame.contains(point)
        }
        return top?[kCGWindowOwnerPID as String] as? pid_t
    }

    // Each of a process's windows moves its top left corner to `origin`, as a person drags it; the runner needs
    // Accessibility for it.
    static func moveWindows(of process: pid_t, to origin: CGPoint) -> AXError {
        var value: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(process), kAXWindowsAttribute as CFString, &value)
        guard read == .success, let windows = value as? [AXUIElement] else { return read }
        var point = origin
        guard let position = AXValueCreate(.cgPoint, &point) else { return .failure }
        for window in windows {
            let moved = AXUIElementSetAttributeValue(window, kAXPositionAttribute as CFString, position)
            guard moved == .success else { return moved }
        }
        return .success
    }

    // The worker's lines for each time it became active before the person came to its window, which name the app in
    // use before it (ADR-0074).
    static func activationsWithoutThePerson(of machine: String) -> [String] {
        ((try? osmates("vm", "logs", machine, "--source", "worker")) ?? "").split(separator: "\n")
            .filter { $0.contains("became active without the person") }.map(String.init)
    }

    // The window's close button of each of a process's windows, pressed as a person would; the runner needs
    // Accessibility for it.
    static func closeWindows(of process: pid_t) -> AXError {
        var value: CFTypeRef?
        let read = AXUIElementCopyAttributeValue(
            AXUIElementCreateApplication(process), kAXWindowsAttribute as CFString, &value)
        guard read == .success, let windows = value as? [AXUIElement] else { return read }
        for window in windows {
            var button: CFTypeRef?
            guard AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &button) == .success,
                let button, CFGetTypeID(button) == AXUIElementGetTypeID()
            else { continue }
            let pressed = AXUIElementPerformAction(
                unsafeDowncast(button, to: AXUIElement.self), kAXPressAction as CFString)
            guard pressed == .success else { return pressed }
        }
        return .success
    }

    // OSMates' own Downloads decisions go, so that a request the tests cause shows; other apps' stay. osmatesd is a
    // tool LaunchServices does not know, and never holds a decision of its own.
    static func resetDownloadsDecisions() throws {
        let serving = PrivacyLog.machinesServingShares(in: try listing())
        guard serving.isEmpty else {
            throw CommandFailure(
                command: "tccutil reset",
                reason: "waits for \(serving.joined(separator: ", ")) to stop: they serve shares")
        }
        for identifier in ["com.osmates.OSMates", "com.osmates.OSMates.Worker"] {
            try run(URL(filePath: "/usr/bin/tccutil"), ["reset", "SystemPolicyDownloadsFolder", identifier])
        }
    }

    // What the privacy log says osmatesd or a worker, and with `includingApp` the app too, asked for since `start`.
    static func privacyRequests(since start: Date, includingApp: Bool = false) throws -> [String] {
        // The trailing comma keeps the UI test runner and the CLI, whose identifiers extend the app's, out.
        let app = ["identifier=com.osmates.OSMates,", "subject=com.osmates.OSMates,"]
        let processes = PrivacyLog.osmatesdAndWorkers + (includingApp ? app : [])
        return PrivacyLog.requests(
            in: try run(URL(filePath: "/usr/bin/log"), PrivacyLog.showArguments(since: start)), by: processes)
    }

    // MARK: - Files a person hands the app (ADR-0122)

    // The file's icon in a Finder window that reveals it, which a test drags as a person does.
    @MainActor
    static func finderIcon(of file: URL) throws -> XCUIElement {
        try run(URL(filePath: "/usr/bin/open"), ["-R", file.path])
        let finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        let icon = finder.windows.firstMatch.descendants(matching: .any)[file.lastPathComponent].firstMatch
        XCTAssertTrue(icon.waitForExistence(timeout: 10), "\(file.lastPathComponent) in Finder")
        return icon
    }

    // A window over the icon or the drop point fails the test by name instead of taking the drag.
    @MainActor
    static func drag(_ file: URL, to target: XCUIElement, inTheApp: Bool = true) throws {
        let icon = try finderIcon(of: file)
        let end = CGPoint(x: target.frame.midX, y: target.frame.midY)
        expectOnTop("com.apple.finder", at: CGPoint(x: icon.frame.midX, y: icon.frame.midY))
        if inTheApp {
            expectOnTop("com.osmates.OSMates", at: end)
        }
        dragging(file, from: icon.frame, to: end, inTheApp: inTheApp) {
            icon.press(forDuration: 0.5, thenDragTo: target)
        }
    }

    @MainActor
    static func drag(_ file: URL, to target: XCUICoordinate) throws {
        let icon = try finderIcon(of: file)
        expectOnTop("com.apple.finder", at: CGPoint(x: icon.frame.midX, y: icon.frame.midY))
        expectOnTop("com.osmates.OSMates", at: target.screenPoint)
        dragging(file, from: icon.frame, to: target.screenPoint, inTheApp: true) {
            icon.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(
                forDuration: 0.5, thenDragTo: target)
        }
    }

    private static func expectOnTop(
        _ bundle: String, at point: CGPoint, file: StaticString = #filePath, line: UInt = #line
    ) {
        let top = process(atTopOf: point).flatMap { NSRunningApplication(processIdentifier: $0) }
        XCTAssertEqual(
            top?.bundleIdentifier, bundle,
            "the window on top at \(point) is \(top?.localizedName ?? "none"); the windows, front to back: "
                + "\(windowOrder())", file: file, line: line)
    }

    // A drag into the app that no view took (DropLog) fails here, not at what the drop was to open.
    @MainActor
    private static func dragging(_ file: URL, from icon: CGRect, to end: CGPoint, inTheApp: Bool, _ drag: () -> Void) {
        XCTContext.runActivity(named: "Drag \(file.lastPathComponent)") { activity in
            let ends = XCTAttachment(
                string: "from \(icon) to \(end)\nwindows, front to back:\n"
                    + windowOrder().joined(separator: "\n"))
            ends.lifetime = .keepAlways
            activity.add(ends)
            let before = drops().count
            drag()
            guard inTheApp else { return }
            var taken: [Drop] = []
            _ = waitUntil(timeout: 5) {
                taken = Array(drops().dropFirst(before))
                return !taken.isEmpty
            }
            let log = XCTAttachment(
                string: taken.isEmpty
                    ? "no view of OSMates took a drop"
                    : taken.map { "\($0.target): \($0.files)" }.joined(separator: "\n"))
            log.name = "drops OSMates took"
            log.lifetime = .keepAlways
            activity.add(log)
            let dragged = file.resolvingSymlinksInPath()
            XCTAssertTrue(
                taken.contains { $0.files.contains { URL(filePath: $0).resolvingSymlinksInPath() == dragged } },
                "no view of OSMates took \(file.lastPathComponent) within 5 s of the drag; it took "
                    + (taken.isEmpty ? "nothing" : taken.map { "\($0.files) at \($0.target)" }.joined(separator: ", ")))
        }
    }

    private struct Drop: Decodable {
        var target: String
        var files: [String]
    }

    private static func drops() -> [Drop] {
        let text = (try? String(contentsOf: dropLog, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").compactMap { try? JSONDecoder().decode(Drop.self, from: Data($0.utf8)) }
    }

    // An ISO 9660 image with Joliet names and no UDF volume, as a Linux ISO is without Windows Setup.
    static func makeISO9660(in folder: URL) throws -> URL {
        let source = folder.appending(path: "iso-source", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try Data("OSMates UI test\n".utf8).write(to: source.appending(path: "README.TXT"))
        let image = folder.appending(path: "linux.iso")
        try run(
            URL(filePath: "/usr/bin/hdiutil"), ["makehybrid", "-iso", "-joliet", "-o", image.path, source.path],
            timeout: 60)
        return image
    }

    // A UDF and ISO 9660 disc of the layout's files, as Microsoft's media is made.
    static func windowsDisc(_ layout: [String: Data], named name: String, in folder: URL) throws -> URL {
        let root = folder.appending(path: "\(name)-root", directoryHint: .isDirectory)
        for (path, data) in layout {
            let file = root.appending(path: path)
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: file)
        }
        let image = folder.appending(path: name)
        try run(
            URL(filePath: "/usr/bin/hdiutil"), ["makehybrid", "-quiet", "-udf", "-iso", "-o", image.path, root.path],
            timeout: 60)
        return image
    }

    // The Dock's items of that name; every worker's tile reads as OSMates too.
    @MainActor
    static func dockItems(named name: String) -> [XCUIElement] {
        let dock = XCUIApplication(bundleIdentifier: "com.apple.dock")
        return dock.descendants(matching: .dockItem).matching(NSPredicate(format: "label == %@", name))
            .allElementsBoundByIndex
    }

    // The quarantine a browser gives a download, which Launch Services checks before it opens the file.
    static func quarantine(_ file: URL) throws {
        var values = URLResourceValues()
        values.quarantineProperties = [
            kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload,
            kLSQuarantineAgentNameKey as String: "OSMatesUITests",
        ]
        var file = file
        try file.setResourceValues(values)
    }
}

extension XCUIElement {
    // The library's row of a machine or a creation.
    func row(_ name: String) -> XCUIElement {
        descendants(matching: .any).matching(identifier: "machine.\(name)").firstMatch
    }

    // A Settings sidebar's pane: macOS 27 puts its name in the cell's text, not on the cell.
    func pane(_ name: String) -> XCUIElement {
        outlines.cells.containing(UITestSupport.texts("==", name)).firstMatch
    }
}
