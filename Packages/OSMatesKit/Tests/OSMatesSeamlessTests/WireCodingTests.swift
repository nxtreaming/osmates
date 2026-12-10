import Foundation
import IOSurface
import OSMatesSeamlessWire
import Testing
import XPC

// Each kind of message crosses as an XPCDictionary and comes back the same, and a receiver refuses what no sender of
// its kind sends, before it decodes more than the kind's limit (ADR-0249).
@Suite(.timeLimit(.minutes(1))) struct WireCodingTests {
    static let png = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3])

    static func spec(_ id: UInt64, order: Int = 0, ownedBy: UInt64 = 0, title: String = "Notepad") -> HostWindowSpec {
        HostWindowSpec(
            id: id, title: title, frame: WireRect(x: 100, y: 200, width: 640, height: 480),
            content: WireRect(x: 4, y: 4, width: 632, height: 472),
            crop: WirePixelRect(x: 208, y: 1000, width: 1264, height: 944), cornerRadius: 4, canBecomeKey: true,
            ignoresInput: false, minimized: false, ownedBy: ownedBy, order: order, front: false, listed: true)
    }

    static func cursor(width: Int = 32, height: Int = 32, bytes: Int? = nil) -> WireCursor {
        WireCursor(
            width: width, height: height, hotX: 1, hotY: 2, pointsWide: Double(width) / 2,
            pixels: Data(repeating: 0x7F, count: bytes ?? width * height * 4))
    }

    static func surface(width: Int = 64, height: Int = 48) -> IOSurface {
        IOSurface(properties: [
            .width: width, .height: height, .bytesPerElement: 4, .bytesPerRow: width * 4, .pixelFormat: 0x4247_5241,
        ])!
    }

    // A dictionary as a sender of another build or a broken one might write it.
    static func raw(_ json: String, padding: Int = 0, extra: [String: xpc_object_t] = [:]) -> XPCDictionary {
        var data = Data(json.utf8)
        data.append(Data(repeating: 0x20, count: padding))
        var dictionary = XPCDictionary()
        dictionary[WireKeys.message] = data.withUnsafeBytes { xpc_data_create($0.baseAddress, $0.count) }
        for (key, value) in extra {
            dictionary[key] = value
        }
        return dictionary
    }

    @Test func hostMessagesComeBackTheSame() throws {
        let messages: [HostMessage] = [
            .hello(build: "0.4.0 abc", app: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", opened: true),
            .hello(build: "0.4.0 abc", app: nil, opened: false),
            .windows([
                HostWindowState(
                    id: 7, windowNumber: 42, isKey: true, isMain: true, isMiniaturized: false, isVisible: true,
                    frame: WireRect(x: -1440, y: 20, width: 800, height: 600)),
                HostWindowState(
                    id: 8, windowNumber: 43, isKey: false, isMain: false, isMiniaturized: true, isVisible: false),
            ]),
            .active(true),
            .pointer(WirePointer(kind: .down, button: 0, x: 10.5, y: -20, window: 7, clickCount: 2)),
            .pointer(
                WirePointer(kind: .scroll, x: 1, y: 2, deltaX: -3.5, deltaY: 12, precise: true, phase: 4, window: 7)),
            .key(
                WireKey(
                    serial: 9, kind: .down, keyCode: 12, modifiers: 1 << 20, characters: "q", isRepeat: false,
                    window: 7,
                    keyboardType: 40, menusTook: true)),
            .paste(WirePaste(text: "hello", image: Self.png, files: ["/Users/me/a.txt"])),
            .act(window: 7, action: .minimize),
            .quitApp,
            .released(slot: 2, number: 99),
            .leave,
        ]
        for message in messages {
            #expect(try HostMessage(message.encoded()) == message, "\(message)")
        }
    }

    @Test func workerMessagesComeBackTheSame() throws {
        let messages: [WorkerMessage] = [
            .welcome(machineName: "Windows 11", appName: "Notepad"),
            .welcome(machineName: "Windows 11", appName: nil),
            .frame(slot: 1, number: 12),
            .windows([Self.spec(1), Self.spec(2, order: 1, ownedBy: 1)]),
            .activate,
            .yield(to: 501),
            .cursor(Self.cursor()),
            .cursor(nil),
            .keySteps(serial: 4, menus: true),
            .beep,
            .attention,
            .end(reason: "The machine stopped."),
            .end(reason: nil),
        ]
        for message in messages {
            let decoded = try WorkerMessage.decoded(from: message.encoded())
            #expect(decoded.message == message && decoded.surface == nil, "\(message)")
        }
    }

    @Test func aSurfaceRidesBesideItsMessage() throws {
        let surface = Self.surface()
        let dictionary = try WorkerMessage.surface(slot: 2, width: 64, height: 48).encoded(surface: surface)
        let decoded = try WorkerMessage.decoded(from: dictionary)
        #expect(decoded.message == .surface(slot: 2, width: 64, height: 48))
        #expect(decoded.surface?.width == 64 && decoded.surface?.height == 48)
        #expect(decoded.surface.map { IOSurfaceGetID($0) } == IOSurfaceGetID(surface), "the same surface, not a copy")
    }

    // XPC's coder carries the envelopes, which have no endpoint but in the answer that needs one.
    @Test func launcherMessagesComeBackTheSame() throws {
        let request = LauncherRequest.connect(
            machine: "6F1D3C1A-2B44-4E5C-9A3B-1C2D3E4F5A6B", app: "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App",
            build: "0.4.0 abc", opened: true)
        let message = try JSONDecoder().decode(
            LauncherMessage.self, from: JSONEncoder().encode(LauncherMessage(request)))
        #expect(try message.request() == request)
        for answer in [LauncherAnswer.rewritten, .refused(reason: "The machine has no agent.")] {
            let reply = try JSONDecoder().decode(LauncherReply.self, from: JSONEncoder().encode(LauncherReply(answer)))
            let decoded = try reply.answer()
            #expect(decoded.answer == answer && decoded.endpoint == nil)
        }
        let listener = XPCListener { $0.reject(reason: "Only the test's endpoint is wanted.") }
        defer { listener.cancel() }
        let decoded = try LauncherReply(.endpoint, endpoint: listener.endpoint).answer()
        #expect(decoded.answer == .endpoint && decoded.endpoint == listener.endpoint)
    }

    @Test func aMessageOverItsKindsLimitIsRefusedBeforeItIsDecoded() throws {
        let hello = #"{"hello":{"build":"b","opened":true}}"#
        #expect(throws: WireError.tooLarge(bytes: WireLimits.message + 1, limit: WireLimits.message)) {
            try HostMessage(Self.raw(hello, padding: WireLimits.message + 1 - hello.utf8.count))
        }
        let paste = #"{"paste":{"_0":{"files":[],"concealed":false}}}"#
        #expect(throws: WireError.tooLarge(bytes: WireLimits.pasteMessage + 1, limit: WireLimits.pasteMessage)) {
            try HostMessage(Self.raw(paste, padding: WireLimits.pasteMessage + 1 - paste.utf8.count))
        }
        #expect(throws: Never.self) {
            try HostMessage(Self.raw(paste, padding: WireLimits.message))
        }
        let beep = #"{"beep":{}}"#
        #expect(throws: WireError.tooLarge(bytes: WireLimits.message + 1, limit: WireLimits.message)) {
            try WorkerMessage.decoded(from: Self.raw(beep, padding: WireLimits.message + 1 - beep.utf8.count))
        }
        let rewritten = #"{"rewritten":{}}"#
        let launcher = WireLimits.launcherMessage
        let padded = rewritten + String(repeating: " ", count: launcher + 1 - rewritten.utf8.count)
        let reply = try JSONDecoder().decode(
            LauncherReply.self, from: JSONSerialization.data(withJSONObject: ["m": padded]))
        #expect(throws: WireError.tooLarge(bytes: launcher + 1, limit: launcher)) { try reply.answer() }
    }

    @Test func aMessageThatIsNoneIsRefused() {
        #expect(throws: WireError.self) { try HostMessage(XPCDictionary()) }
        var text = XPCDictionary()
        text[WireKeys.message] = #"{"leave":{}}"#
        #expect(throws: WireError.self) { try HostMessage(text) }
        #expect(throws: WireError.self) { try HostMessage(Self.raw(#"{"leave":{}"#)) }
        #expect(throws: WireError.self) { try HostMessage(Self.raw(#"{"fly":{}}"#)) }
    }

    @Test func aCursorIsAtMost256PixelsWithExactlyItsBytes() throws {
        #expect(throws: Never.self) { try WorkerMessage.cursor(Self.cursor(width: 256, height: 256)).encoded() }
        for cursor in [
            Self.cursor(width: 257, height: 16), Self.cursor(width: 16, height: 0),
            Self.cursor(bytes: 32 * 32 * 4 - 1), Self.cursor(bytes: 32 * 32 * 4 + 4),
            WireCursor(width: 4, height: 4, hotX: 4, hotY: 0, pointsWide: 2, pixels: Data(count: 64)),
            WireCursor(width: 4, height: 4, hotX: 0, hotY: 0, pointsWide: .infinity, pixels: Data(count: 64)),
        ] {
            #expect(throws: WireError.self, "\(cursor.width)x\(cursor.height)") {
                try WorkerMessage.cursor(cursor).encoded()
            }
        }
        let wide = Self.cursor(width: 257, height: 1)
        let json = try String(decoding: JSONEncoder().encode(WorkerMessage.cursor(wide)), as: UTF8.self)
        #expect(throws: WireError.self) { try WorkerMessage.decoded(from: Self.raw(json)) }
    }

    @Test func windowsAreAtMost64AndEachOnce() throws {
        #expect(throws: Never.self) { try WorkerMessage.windows((1...64).map { Self.spec($0) }).encoded() }
        #expect(throws: WireError.self) { try WorkerMessage.windows((1...65).map { Self.spec($0) }).encoded() }
        #expect(throws: WireError.self) { try WorkerMessage.windows([Self.spec(1), Self.spec(1)]).encoded() }
        #expect(throws: WireError.self) {
            try WorkerMessage.windows([Self.spec(1, title: String(repeating: "a", count: 1025))]).encoded()
        }
        var inverted = Self.spec(1)
        inverted.frame.width = -1
        #expect(throws: WireError.self) { try WorkerMessage.windows([inverted]).encoded() }
        var far = Self.spec(1)
        far.content.x = .nan
        #expect(throws: WireError.self) { try WorkerMessage.windows([far]).encoded() }
        let states = (0...64).map {
            HostWindowState(
                id: $0, windowNumber: 0, isKey: false, isMain: false, isMiniaturized: false, isVisible: true)
        }
        #expect(throws: WireError.self) { try HostMessage.windows(states).encoded() }
    }

    @Test func aSurfaceComesWithItsMessageAlone() throws {
        let surface = Self.surface()
        #expect(throws: WireError.self) { try WorkerMessage.surface(slot: 0, width: 64, height: 48).encoded() }
        #expect(throws: WireError.self) {
            try WorkerMessage.surface(slot: 0, width: 32, height: 48).encoded(surface: surface)
        }
        #expect(throws: WireError.self) {
            try WorkerMessage.surface(slot: WireLimits.slots, width: 64, height: 48).encoded(surface: surface)
        }
        #expect(throws: WireError.self) { try WorkerMessage.frame(slot: 0, number: 1).encoded(surface: surface) }
        let besideAFrame = Self.raw(
            #"{"frame":{"slot":0,"number":1}}"#, extra: [WireKeys.surface: IOSurfaceCreateXPCObject(surface)])
        #expect(throws: WireError.self) { try WorkerMessage.decoded(from: besideAFrame) }
        let notASurface = Self.raw(
            #"{"surface":{"slot":0,"width":64,"height":48}}"#, extra: [WireKeys.surface: xpc_string_create("s")])
        #expect(throws: WireError.self) { try WorkerMessage.decoded(from: notASurface) }
    }

    @Test func anEndpointComesWithItsAnswerAlone() throws {
        #expect(throws: WireError.self) { try LauncherReply(.endpoint) }
        let listener = XPCListener { $0.reject(reason: "Only the test's endpoint is wanted.") }
        defer { listener.cancel() }
        #expect(throws: WireError.self) { try LauncherReply(.rewritten, endpoint: listener.endpoint) }
        let bare = try JSONDecoder().decode(LauncherReply.self, from: Data(#"{"m":"{\"endpoint\":{}}"}"#.utf8))
        #expect(throws: WireError.self) { try bare.answer() }
        let broken = try JSONDecoder().decode(LauncherMessage.self, from: Data(#"{"m":"{\"connect\":{}}"}"#.utf8))
        #expect(throws: WireError.self) { try broken.request() }
    }

    @Test func aPasteHoldsAnImageAndPathsWithinBounds() {
        let tiff = Data([0x4D, 0x4D, 0x00, 0x2A, 0])
        #expect(throws: Never.self) { try HostMessage.paste(WirePaste(image: tiff)).encoded() }
        let refused = [
            WirePaste(image: Data("GIF89a".utf8)),
            WirePaste(image: Self.png + Data(count: WireLimits.pasteImage)),
            WirePaste(text: String(repeating: "a", count: WireLimits.pasteText + 1)),
            WirePaste(files: ["relative/path"]),
            WirePaste(files: ["/a\0b"]),
            WirePaste(files: Array(repeating: "/a", count: WireLimits.pasteFiles + 1)),
        ]
        for paste in refused {
            #expect(throws: WireError.self) { try HostMessage.paste(paste).encoded() }
        }
    }

    @Test func numbersNoSenderSendsAreRefused() {
        #expect(throws: WireError.self) {
            try HostMessage.pointer(WirePointer(kind: .move, x: .infinity, y: 0, window: 1)).encoded()
        }
        #expect(throws: WireError.self) {
            try HostMessage.pointer(WirePointer(kind: .down, button: 32, x: 0, y: 0, window: 1)).encoded()
        }
        #expect(throws: WireError.self) { try HostMessage.released(slot: -1, number: 1).encoded() }
        #expect(throws: WireError.self) { try WorkerMessage.yield(to: 0).encoded() }
        #expect(throws: WireError.self) {
            try LauncherMessage(
                .connect(
                    machine: "m", app: String(repeating: "a", count: WireLimits.appID + 1), build: "b", opened: true))
        }
    }
}
