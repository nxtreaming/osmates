import AppKit
import IOSurface
import OSMatesSeamlessWire
import Synchronization
import Testing
import XPC

@testable import OSMatesSeamlessHost

// A host's order of its windows, its keys, cursor, paste and frames, without a window on screen (ADR-0249).
@MainActor
@Suite(.timeLimit(.minutes(1))) struct SeamlessHostTests {
    static func spec(_ id: UInt64, order: Int, ownedBy: UInt64 = 0, front: Bool = false) -> HostWindowSpec {
        var spec = WireCodingTests.spec(id, order: order, ownedBy: ownedBy)
        spec.front = front
        return spec
    }

    // A dialog stays right above its window wherever the guest puts either, its own dialog above it in turn.
    @Test func ownedWindowsGoRightAboveTheirWindow() {
        let specs = [
            Self.spec(1, order: 3), Self.spec(2, order: 1), Self.spec(3, order: 0, ownedBy: 1),
            Self.spec(4, order: 5, ownedBy: 3), Self.spec(5, order: 2, ownedBy: 99),
        ]
        #expect(SeamlessOrder.frontToBack(specs) == [4, 3, 1, 2, 5])
        #expect(
            SeamlessOrder.frontToBack(
                specs.map {
                    var spec = $0
                    spec.ownedBy = 0
                    return spec
                }) == [3, 2, 5, 1, 4])
    }

    @Test func aWindowToBringForwardGoesFirstWithItsOwnWindows() {
        let specs = [Self.spec(1, order: 0), Self.spec(2, order: 1, front: true), Self.spec(3, order: 2, ownedBy: 2)]
        #expect(SeamlessOrder.frontToBack(specs) == [3, 2, 1])
    }

    @Test func aLoopOfOwnersKeepsEveryWindowOnce() {
        let specs = [Self.spec(1, order: 1, ownedBy: 2), Self.spec(2, order: 0, ownedBy: 1), Self.spec(3, order: 2)]
        let order = SeamlessOrder.frontToBack(specs)
        #expect(order.count == 3 && Set(order) == [1, 2, 3] && order.last == 3)
    }

    // On AZERTY the key in Q's place types A, so ⌘ with the key that types Q quits, wherever it is.
    @Test func theHostKeepsItsOwnKeyEquivalents() {
        func kept(_ characters: String, _ flags: NSEvent.ModifierFlags, keyCode: UInt16 = 0) -> Bool {
            SeamlessKeys.isTheMenus(characters: characters, keyCode: keyCode, flags: flags)
        }
        for letter in ["q", "h", "m", "v", "`"] {
            #expect(kept(letter, .command), "⌘\(letter)")
        }
        #expect(kept("Q", [.command, .capsLock]))
        #expect(kept("h", [.command, .option]))
        #expect(kept("§", .command, keyCode: SeamlessKeys.grave) && kept("`", [.command, .shift]))
        for (letter, flags) in [
            ("c", NSEvent.ModifierFlags.command), ("w", .command), ("q", [.command, .control]),
            ("h", [.command, .shift]),
            ("v", [.command, .option]), ("q", []), ("m", .control),
        ] {
            #expect(!kept(letter, flags), "\(letter) \(flags)")
        }
    }

    @Test func aKeyWaitsForTheWorkersStepsAndTheMenusKeepTheirs() throws {
        let keys = SeamlessKeys()
        let log = Log<WireKey>()
        keys.window = { _ in 7 }
        keys.send = { log.items.append($0) }
        var sent: [WireKey] { log.items }
        func event(_ type: NSEvent.EventType, _ characters: String, _ flags: NSEvent.ModifierFlags, _ code: UInt16)
            throws -> NSEvent
        {
            try #require(
                NSEvent.keyEvent(
                    with: type, location: .zero, modifierFlags: flags, timestamp: 0, windowNumber: 0, context: nil,
                    characters: characters, charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code))
        }
        #expect(keys.handle(try event(.keyDown, "a", [], 0)) == nil, "a key for the guest goes no further")
        #expect(sent.last?.kind == .down && sent.last?.window == 7 && sent.last?.menusTook == false)
        let cycle = try event(.keyDown, "`", .command, SeamlessKeys.grave)
        #expect(keys.handle(cycle) === cycle, "⌘` goes on to the menus")
        #expect(sent.last?.menusTook == true && sent.last?.keyCode == SeamlessKeys.grave)
        #expect(keys.handle(try event(.keyUp, "`", .command, SeamlessKeys.grave)) != nil, "and so does its release")
        #expect(sent.count == 2)
        #expect(keys.handle(try event(.keyUp, "a", [], 0)) == nil)
        #expect(sent.last?.kind == .up && sent.count == 3)
        keys.window = { _ in nil }
        let elsewhere = try event(.keyDown, "a", [], 0)
        #expect(keys.handle(elsewhere) === elsewhere, "a key for another window is AppKit's")
    }

    @Test func theCursorIsTheGuestsAtItsSizeInPoints() throws {
        let cursor = SeamlessCursor.cursor(of: WireCodingTests.cursor(width: 32, height: 16))
        #expect(cursor.image.size == NSSize(width: 16, height: 8))
        #expect(cursor.hotSpot == NSPoint(x: 0.5, y: 1))
        let image = try #require(SeamlessCursor.image(of: WireCodingTests.cursor(width: 32, height: 16)))
        #expect(image.width == 32 && image.height == 16, "the image keeps the guest's pixels")
        #expect(SeamlessCursor.cursor(of: nil) === SeamlessCursor.hidden)
        #expect(SeamlessCursor.cursor(of: WireCodingTests.cursor(bytes: 3)) === SeamlessCursor.hidden)
    }

    @Test func pasteTakesFilesAloneOrTextAndAnImage() throws {
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("com.osmates.tests.paste.\(UUID().uuidString)"))
        defer { pasteboard.releaseGlobally() }
        #expect(SeamlessPaste.read(from: pasteboard) == nil)
        pasteboard.clearContents()
        pasteboard.setString("hello", forType: .string)
        pasteboard.setData(WireCodingTests.png, forType: .png)
        #expect(SeamlessPaste.read(from: pasteboard) == WirePaste(text: "hello", image: WireCodingTests.png))
        pasteboard.clearContents()
        pasteboard.setString("secret", forType: .string)
        pasteboard.setData(Data(), forType: NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType"))
        #expect(SeamlessPaste.read(from: pasteboard) == WirePaste(text: "secret", concealed: true))
        pasteboard.clearContents()
        let files = [URL(filePath: "/tmp/a.txt"), URL(filePath: "/tmp/b c.png")]
        pasteboard.writeObjects(files as [NSURL])
        #expect(SeamlessPaste.read(from: pasteboard) == WirePaste(files: ["/tmp/a.txt", "/tmp/b c.png"]))
        pasteboard.clearContents()
        pasteboard.setData(Data("GIF89a".utf8), forType: .png)
        #expect(SeamlessPaste.read(from: pasteboard) == nil, "bytes that are no PNG are no image")
    }

    @Test func aCropPastTheDisplaysEdgeCopiesWhatIsOnIt() {
        let inside = SeamlessContentView.blit(
            of: WirePixelRect(x: 10, y: 20, width: 100, height: 50), width: 640, height: 480)
        #expect(
            inside
                == SeamlessContentView.Blit(
                    source: WirePixelRect(x: 10, y: 20, width: 100, height: 50), destinationX: 0, destinationY: 0,
                    clears: false))
        let corner = SeamlessContentView.blit(
            of: WirePixelRect(x: -8, y: 460, width: 100, height: 50), width: 640, height: 480)
        #expect(
            corner
                == SeamlessContentView.Blit(
                    source: WirePixelRect(x: 0, y: 460, width: 92, height: 20), destinationX: 8, destinationY: 0,
                    clears: true))
        #expect(
            SeamlessContentView.blit(of: WirePixelRect(x: 640, y: 0, width: 10, height: 10), width: 640, height: 480)
                == nil)
        #expect(
            SeamlessContentView.blit(of: WirePixelRect(x: 0, y: 0, width: 0, height: 10), width: 640, height: 480)
                == nil)
    }

    // The host keeps the newest frame to draw windows from and gives back each older one; a frame of a slot it has no
    // surface for goes back at once.
    @Test func framesGoBackOnceANewerOneCame() throws {
        _ = NSApplication.shared
        let log = Log<HostMessage>()
        let transport = DirectSeamlessTransport { log.items.append($0) }
        let host = SeamlessHost(transport: transport, hello: SeamlessHost.Hello(build: "b", app: "a", opened: true))
        let welcomed = Log<String>()
        let ended = Log<String?>()
        host.welcomed = { name, _ in welcomed.items.append(name) }
        host.ended = { ended.items.append($0) }
        transport.deliver(.welcome(machineName: "early", appName: nil))
        try host.start()
        #expect(log.items.first == .hello(build: "b", app: "a", opened: true))
        #expect(welcomed.items == ["early"], "what came before the host started waits for it")
        log.items = []
        var sent: [HostMessage] { log.items }
        transport.deliver(.surface(slot: 0, width: 64, height: 48), surface: WireCodingTests.surface())
        transport.deliver(.surface(slot: 1, width: 64, height: 48), surface: WireCodingTests.surface())
        transport.deliver(.frame(slot: 0, number: 1))
        #expect(sent.isEmpty)
        transport.deliver(.frame(slot: 1, number: 2))
        #expect(sent == [.released(slot: 0, number: 1)])
        transport.deliver(.frame(slot: 5, number: 3))
        #expect(sent.last == .released(slot: 5, number: 3))
        transport.deliver(.surface(slot: 1, width: 64, height: 48), surface: WireCodingTests.surface())
        #expect(sent.last == .released(slot: 1, number: 2), "a replaced surface's frame is done with")
        transport.deliver(.surface(slot: 0, width: 64, height: 48))
        #expect(sent.count == 3, "a surface message without its surface is dropped")
        transport.deliver(.end(reason: "The machine stopped."))
        #expect(ended.items == ["The machine stopped."] && host.windowCount == 0)
        #expect(throws: Never.self) { try transport.send(.leave) }
    }

    @Test func aMessageOutOfBoundsIsNotSent() throws {
        _ = NSApplication.shared
        let log = Log<HostMessage>()
        let transport = DirectSeamlessTransport { log.items.append($0) }
        let host = SeamlessHost(transport: transport, hello: SeamlessHost.Hello(build: "b", app: nil, opened: false))
        try host.start()
        defer { host.stop() }
        #expect(!host.send(.pointer(WirePointer(kind: .move, x: .nan, y: 0, window: 1))))
        #expect(host.send(.leave) && log.items.last == .leave)
    }

    // osmatesd opens a launcher for windows the guest shows with its argument; nobody waits on that one's alert.
    @Test func onlyALauncherThePersonOpenedAlertsWhenItCannotOpen() {
        let program = "/Users/someone/Applications/OSMates/Windows/Notepad.app/Contents/MacOS/OSMates App"
        let byThePerson = LauncherOpening(arguments: [program])
        let forShownWindows = LauncherOpening(arguments: [program, WireKeys.shownArgument])
        #expect(byThePerson == .byThePerson && byThePerson.alertsWhenItCannotOpen)
        #expect(forShownWindows == .forShownWindows && !forShownWindows.alertsWhenItCannotOpen)
    }
}

// A launcher's session over XPC with an endpoint, as the worker's anonymous listener hands it out.
@MainActor
@Suite(.timeLimit(.minutes(1))) struct XPCSeamlessTransportTests {
    final class Worker: Sendable {
        let received = Mutex<[HostMessage]>([])
        let session = Mutex<XPCSession?>(nil)

        func listen() -> XPCListener {
            XPCListener { [self] request in
                let (decision, accepted) = request.accept { (dictionary: XPCDictionary) -> XPCDictionary? in
                    if let message = try? HostMessage(dictionary) {
                        self.received.withLock { $0.append(message) }
                    }
                    return nil
                }
                session.withLock { $0 = accepted }
                return decision
            }
        }
    }

    static func eventually(_ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < deadline else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    @Test(.timeLimit(.minutes(1))) func messagesCrossBothWaysInOrder() async throws {
        let worker = Worker()
        let listener = worker.listen()
        defer { listener.cancel() }
        let transport = XPCSeamlessTransport(endpoint: listener.endpoint)
        let log = Log<WorkerDelivery>()
        let ended = Log<String?>()
        try transport.start(receiving: { log.items.append($0) }, ended: { ended.items.append($0) })
        defer { transport.cancel() }
        try transport.send(.hello(build: "b", app: "a", opened: true))
        try transport.send(.leave)
        try await Self.eventually { worker.received.withLock { $0.count } == 2 }
        #expect(worker.received.withLock { $0 } == [.hello(build: "b", app: "a", opened: true), .leave])

        let session = try #require(worker.session.withLock { $0 })
        try session.send(message: WorkerMessage.welcome(machineName: "Windows", appName: "Notepad").encoded())
        try session.send(
            message: WorkerMessage.surface(slot: 0, width: 64, height: 48).encoded(surface: WireCodingTests.surface()))
        try session.send(message: WorkerMessage.frame(slot: 0, number: 1).encoded())
        try await Self.eventually { log.items.count == 3 }
        #expect(
            log.items.map(\.message) == [
                .welcome(machineName: "Windows", appName: "Notepad"), .surface(slot: 0, width: 64, height: 48),
                .frame(slot: 0, number: 1),
            ])
        #expect(log.items[1].surface?.width == 64)
        #expect(ended.items.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aMessageOutOfBoundsEndsTheSession() async throws {
        let worker = Worker()
        let listener = worker.listen()
        defer { listener.cancel() }
        let transport = XPCSeamlessTransport(endpoint: listener.endpoint)
        let ended = Log<String?>()
        try transport.start(receiving: { _ in }, ended: { ended.items.append($0) })
        try transport.send(.leave)
        try await Self.eventually { worker.session.withLock { $0 } != nil }
        let session = try #require(worker.session.withLock { $0 })
        try session.send(message: WireCodingTests.raw(#"{"yield":{"to":0}}"#))
        try await Self.eventually { !ended.items.isEmpty }
        #expect(ended.items.first??.contains("out of bounds") == true)
        #expect(throws: Never.self) { try transport.send(.leave) }
    }
}

@MainActor
final class Log<Item> {
    var items: [Item] = []
}
