import CryptoKit
import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

// ADR-0249 point 6: the host refuses only what no Windows gives, as a protocol violation.
@Suite struct GuestWindowListTests {
    typealias Frame = GuestWindowList.Frame

    static let answer = """
        {"generation": 7, "woke": "hook",
         "display": {"x": 0, "y": 0, "width": 2944, "height": 1920, "dpi": 192},
         "workArea": {"left": 0, "top": 0, "right": 2944, "bottom": 1824},
         "foreground": 12345,
         "windows": [{"handle": 12345, "process": 4321, "image": "Notepad.exe",
           "app": "Microsoft.WindowsNotepad_8wekyb3d8bbwe!App", "title": "Untitled - Notepad", "titleCut": false,
           "frame": {"left": 100, "top": 80, "right": 1300, "bottom": 900},
           "outer": {"left": 92, "top": 80, "right": 1308, "bottom": 908},
           "z": 0, "dpi": 192, "state": "normal", "ownedBy": 0, "kind": "main", "topmost": false, "activates": true,
           "enabled": true, "corners": "round", "elevated": false}]}
        """

    static func refused(_ list: GuestWindowList) -> Bool {
        do {
            try list.validate()
            return false
        } catch {
            return error.description.hasPrefix("The agent listed ")
        }
    }

    static func list(_ windows: [GuestWindowList.Window]) -> GuestWindowList {
        FakeGuestDesktop.list(windows)
    }

    static func window(_ handle: UInt64 = 1, z: Int = 0) -> GuestWindowList.Window {
        FakeGuestDesktop.window(handle, z: z)
    }

    @Test func decodesTheAgentsAnswer() throws {
        let list = try JSONDecoder().decode(GuestWindowList.self, from: Data(Self.answer.utf8))
        try list.validate()
        #expect(list.generation == 7 && list.woke == .hook && list.foreground == 12345)
        #expect(list.display == GuestWindowList.Display(x: 0, y: 0, width: 2944, height: 1920, dpi: 192))
        #expect(list.workArea == Frame(left: 0, top: 0, right: 2944, bottom: 1824))
        let window = try #require(list.windows.first)
        #expect(window.frame.width == 1200 && window.frame.height == 820)
        #expect(window.outer == Frame(left: 92, top: 80, right: 1308, bottom: 908))
        #expect(window.kind == .main && window.state == .normal && window.corners == .round)
        #expect(window.activates && window.enabled && !window.elevated && !window.topmost)
    }

    @Test func takesWhatWindowsGivesAtItsEdges() throws {
        var windows = (0..<GuestWindowList.maximumWindows).map { Self.window(UInt64($0 + 1), z: $0 * 2) }
        windows[0].frame = Frame(left: -32767, top: -32767, right: 32767, bottom: 32767)
        windows[0].outer = windows[0].frame
        windows[1].outer = Frame(left: 136, top: 36, right: 1464, bottom: 964)
        windows[2].dpi = 96
        windows[3].dpi = 480
        windows[4].title = String(repeating: "🪟", count: 128)
        windows[5].image = String(repeating: "a", count: 260)
        windows[6].app = String(repeating: "a", count: 512)
        windows[7].ownedBy = 1
        windows[8].ownedBy = 8
        windows[9].ownedBy = 999
        windows[10].state = .minimized
        windows[10].frame = Frame(left: -32000, top: -32000, right: -31840, bottom: -31972)
        windows[10].outer = windows[10].frame
        let list = Self.list(windows)
        try list.validate()
        try GuestWindowList(
            generation: 0, woke: .now, display: nil, workArea: nil, foreground: 0, windows: []
        ).validate()
    }

    @Test(arguments: 0..<20)
    func refusesWhatNoWindowsGives(_ variant: Int) {
        var list = Self.list([Self.window(1, z: 0), Self.window(2, z: 1)])
        switch variant {
        case 0: list.windows = (0...GuestWindowList.maximumWindows).map { Self.window(UInt64($0 + 1), z: $0) }
        case 1: list.windows[0].frame = Frame(left: 0, top: 0, right: 32768, bottom: 10)
        case 2: list.windows[0].outer = Frame(left: -32768, top: 0, right: 1400, bottom: 900)
        case 3: list.windows[0].frame = Frame(left: 900, top: 100, right: 100, bottom: 700)
        case 4: list.windows[0].frame = Frame(left: 100, top: 100, right: 100, bottom: 700)
        case 5: list.windows[0].frame = Frame(left: 100, top: 50, right: 900, bottom: 700)
        case 6: list.windows[0].outer = Frame(left: 135, top: 100, right: 1407, bottom: 907)
        case 7: list.windows[0].dpi = 95
        case 8: list.windows[0].dpi = 481
        case 9: list.windows[0].title = String(repeating: "a", count: 255) + "🪟"
        case 10: list.windows[0].image = String(repeating: "a", count: 261)
        case 11: list.windows[0].app = String(repeating: "a", count: 513)
        case 12: list.windows[1].z = 0
        case 13: list.windows[0].z = -1
        case 14: list.windows[1].handle = 1
        case 15: list.windows[0].handle = 0
        case 16: list.windows[0].ownedBy = 1
        case 17:
            list.windows[0].ownedBy = 2
            list.windows[1].ownedBy = 1
        case 18: list.display?.dpi = 500
        default: list.display = nil
        }
        #expect(Self.refused(list))
    }

    @Test func refusesADisplayPastTheScreensCoordinates() {
        var list = Self.list([])
        list.display = GuestWindowList.Display(x: 30000, y: 0, width: 2944, height: 1920, dpi: 192)
        #expect(Self.refused(list))
        list.display = GuestWindowList.Display(x: 0, y: 0, width: 0, height: 1920, dpi: 192)
        #expect(Self.refused(list))
        list.display = GuestWindowList.Display(x: 0, y: 0, width: 2944, height: 1920, dpi: 192)
        list.workArea = Frame(left: 0, top: 1824, right: 2944, bottom: 0)
        #expect(Self.refused(list))
    }

    @Test func readsFramesOnTheDisplay() {
        var list = Self.list([])
        list.display = GuestWindowList.Display(x: -1920, y: 100, width: 2944, height: 1920, dpi: 192)
        #expect(
            list.onDisplay(Frame(left: -1820, top: 180, right: -620, bottom: 1000))
                == Frame(left: 100, top: 80, right: 1300, bottom: 900))
    }
}

@Suite struct GuestAppListTests {
    static let icon = FakeGuestDesktop.icon().hash

    static func app(_ id: String, name: String = "Notepad") -> GuestApp {
        GuestApp(id: id, name: name, icon: icon)
    }

    static func refused(_ list: GuestAppList) -> Bool {
        do {
            try list.validate()
            return false
        } catch {
            return error.description.hasPrefix("The agent named ")
        }
    }

    static func refused(_ icon: GuestAppIcon) -> Bool {
        do {
            try icon.validate()
            return false
        } catch {
            return error.description.hasPrefix("The agent named ")
        }
    }

    @Test func takesWhatWindowsGivesAtItsEdges() throws {
        var apps = (0..<GuestAppList.maximumApps).map { Self.app("App\($0)") }
        apps[0].id = String(repeating: "a", count: 512)
        apps[1].name = String(repeating: "🪟", count: 64)
        apps[2].name = ""
        try FakeGuestDesktop.apps(apps).validate()
        try FakeGuestDesktop.apps([]).validate()
    }

    @Test(arguments: 0..<9)
    func refusesWhatNoWindowsGives(_ variant: Int) {
        var list = FakeGuestDesktop.apps([Self.app("Microsoft.WindowsNotepad_8wekyb3d8bbwe!App"), Self.app("b")])
        switch variant {
        case 0: list.apps = (0...GuestAppList.maximumApps).map { Self.app("App\($0)") }
        case 1: list.digest = list.digest.uppercased()
        case 2: list.digest = String(list.digest.dropLast())
        case 3: list.apps[0].id = ""
        case 4: list.apps[0].id = String(repeating: "a", count: 513)
        case 5: list.apps[1].id = list.apps[0].id
        case 6: list.apps[0].name = String(repeating: "a", count: 129)
        case 7: list.apps[0].icon = "g" + String(list.apps[0].icon.dropFirst())
        default: list.apps[0].icon = ""
        }
        #expect(Self.refused(list))
    }

    // Windows tells apart ids that Swift's String takes as equal, one composed and one decomposed.
    @Test func takesIdsThatDifferOnlyInTheirUnicodeForm() throws {
        let composed = Self.app("Caf\u{E9}.exe")
        let decomposed = Self.app("Cafe\u{301}.exe")
        #expect(composed.id == decomposed.id, "a String compares them canonically")
        try FakeGuestDesktop.apps([composed, decomposed]).validate()
        #expect(Self.refused(FakeGuestDesktop.apps([composed, composed])))
    }

    @Test func takesAnIconWhoseHashIsItsPixels() throws {
        let icon = FakeGuestDesktop.icon()
        try icon.validate()
        #expect(icon.pixels.count == 256 * 256 * 4)
        #expect(icon.hash == SHA256.hash(data: icon.pixels).map { String(format: "%02x", $0) }.joined())
    }

    @Test(arguments: 0..<5)
    func refusesAnIconThatIsNotItsPixels(_ variant: Int) {
        var icon = FakeGuestDesktop.icon()
        switch variant {
        case 0: icon.width = 128
        case 1: icon.height = 512
        case 2: icon.pixels.removeLast()
        case 3: icon.pixels[0] ^= 1
        default: icon.hash = icon.hash.uppercased()
        }
        #expect(Self.refused(icon))
    }
}
