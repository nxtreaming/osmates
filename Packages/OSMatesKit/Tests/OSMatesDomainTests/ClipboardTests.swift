import Foundation
import OSMatesDomain
import Testing

@Suite struct ClipboardTests {
    // A PNG's signature and IHDR, which is all ClipboardImage reads.
    static func png(width: UInt32, height: UInt32) -> Data {
        var data = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 0, 0, 0, 13])
        data.append(contentsOf: Array("IHDR".utf8))
        for value in [width, height] {
            withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
        }
        data.append(contentsOf: [8, 6, 0, 0, 0])
        return data
    }

    @Test func sharingDirections() throws {
        #expect(ClipboardSharing.allCases.map(\.rawValue) == ["off", "to-guest", "to-mac", "both"])
        #expect(ClipboardSharing.allCases.map(\.carriesToGuest) == [false, true, false, true])
        #expect(ClipboardSharing.allCases.map(\.carriesToMac) == [false, false, true, true])
        // FreeBSD has no agent to carry it (ADR-0207).
        #expect(
            GuestOperatingSystem.allCases.allSatisfy {
                ClipboardSharing.standard(for: $0) == ($0 == .freeBSD ? .off : .both)
            })
        #expect(throws: ClipboardError.self) { try ClipboardSharing.both.validate(for: .freeBSD) }
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(ClipboardSharing.self, from: Data("\"on\"".utf8))
        }
        try ClipboardSharing.both.validate(for: .windows)
        try ClipboardSharing.toMac.validate(for: .linux)
        try ClipboardSharing.toGuest.validate(for: .macOS)
        try ClipboardSharing.off.validate(for: nil)
        #expect(throws: ClipboardError.notOnThisGuest(nil)) { try ClipboardSharing.both.validate(for: nil) }
    }

    // Linux's agent shares plain text only: the rest is left out with its reason, both ways.
    @Test func linuxCarriesTextOnly() throws {
        let image = try ClipboardImage(png: Self.png(width: 2, height: 2))
        let (content, leftOut) = ClipboardContent(text: "a\nb", image: image).fitting(for: .linux)
        #expect(content == ClipboardContent(text: "a\nb"))
        #expect(leftOut == [ClipboardLeftOut(.image, ClipboardError.textOnly(.image).description)])
        let files = ClipboardContent(text: "a.txt", files: ["/a.txt"]).fitting(for: .linux)
        #expect(files.content.isEmpty && files.leftOut.map(\.part) == [.files])
        #expect(ClipboardContent(text: "a", image: image).fitting(for: .windows).leftOut.isEmpty)
        #expect(ClipboardText.forGuest("a\nb", system: .linux) == "a\nb")
        #expect(ClipboardText.forMac("a\r\nb", system: .linux) == "a\r\nb")

        let digest = String(repeating: "a", count: 64)
        let state = GuestClipboardState(
            sequence: 1, origin: .guest, user: "dat", folder: "/home/dat", text: .init(bytes: 1, digest: digest),
            image: .init(width: 2, height: 2, digest: digest), files: .init(count: 1, bytes: 1, digest: digest))
        #expect(state.fitting(for: .windows).parts == [.text, .image, .files])
        let linux = state.fitting(for: .linux)
        #expect(linux.parts == [.text])
        #expect(
            linux.leftOut == [
                ClipboardLeftOut(.image, ClipboardError.textOnly(.image).description),
                ClipboardLeftOut(.files, ClipboardError.textOnly(.files).description),
            ])
    }

    // ⌘V is the Mac's while the setting carries to the guest and its agent has not said it cannot share.
    @Test func theMacTakesThePasteWhileTheGuestCanShare() {
        #expect(ClipboardStatus(sharing: .both, channel: .ready(user: "dat")).takesMacPaste)
        #expect(ClipboardStatus(sharing: .toGuest, channel: .waitingForSignIn).takesMacPaste)
        #expect(!ClipboardStatus(sharing: .toMac, channel: .ready(user: "dat")).takesMacPaste)
        #expect(!ClipboardStatus(sharing: .both, channel: .unavailable("xclip is not installed")).takesMacPaste)
    }

    @Test(arguments: [("a\nb", "a\r\nb"), ("a\rb", "a\rb"), ("\n\n", "\r\n\r\n"), ("ü\n", "ü\r\n"), ("", "")])
    func convertsLineEndings(mac: String, windows: String) {
        #expect(ClipboardText.forGuest(mac, system: .windows) == windows)
        #expect(ClipboardText.forMac(windows, system: .windows) == mac)
        #expect(ClipboardText.forGuest(mac, system: .macOS) == mac)
    }

    @Test func doesNotDoubleCRLF() {
        #expect(ClipboardText.forGuest("a\r\nb", system: .windows) == "a\r\nb")
        #expect(ClipboardText.forMac("a\r\nb\r", system: .windows) == "a\nb\r")
    }

    @Test func readsThePNGHeader() throws {
        let image = try ClipboardImage(png: Self.png(width: 640, height: 480))
        #expect((image.width, image.height) == (640, 480))
        try image.validate()

        var badType = Self.png(width: 1, height: 1)
        badType[12] = UInt8(ascii: "X")
        for png in [Data(), Self.png(width: 1, height: 1).prefix(20), badType, Self.png(width: 0, height: 1)] {
            #expect(throws: ClipboardError.notAPNG) { try ClipboardImage(png: png) }
        }
    }

    @Test func refusesImagesOverTheLimits() throws {
        for (width, height) in [(16385, 1), (1, 16385), (6000, 6000)] {
            let image = try ClipboardImage(png: Self.png(width: UInt32(width), height: UInt32(height)))
            #expect(throws: ClipboardError.imageTooLarge(width: width, height: height)) { try image.validate() }
        }
        #expect(ClipboardLimits.imageFits(width: 16384, height: 2048))
        let set = ClipboardSet(
            stage: 1, png: ClipboardRange(offset: 0, length: UInt64(ClipboardLimits.maximumPNG) + 1))
        #expect(throws: ClipboardError.pngTooLarge(bytes: ClipboardLimits.maximumPNG + 1)) { try set.validate() }
    }

    @Test func refusesTextOverTheLimit() throws {
        let text = String(repeating: "a", count: ClipboardLimits.maximumText + 1)
        let (content, leftOut) = ClipboardContent(
            text: text, image: try ClipboardImage(png: Self.png(width: 2, height: 2))
        )
        .fitting(for: .windows)
        #expect(content.text == nil && content.image != nil)
        #expect(leftOut.map(\.part) == [.text])
        #expect(leftOut.first?.reason.contains("copy it as a file instead") == true)
        let lines = String(repeating: "a", count: ClipboardLimits.maximumText - 2) + "\n\n"
        #expect(ClipboardContent(text: lines).fitting(for: .windows).leftOut.map(\.part) == [.text], "with CR-LF")
        #expect(ClipboardContent(text: lines).fitting(for: .macOS).leftOut.isEmpty)
        #expect(ClipboardText.guestLength(of: "a\r\nb\nc", system: .windows) == 7)
        let state = GuestClipboardState(
            sequence: 2, origin: .guest, user: "dat", folder: "C:\\Temp",
            text: .init(bytes: UInt64(ClipboardLimits.maximumText) + 1, digest: nil))
        #expect(state.fitting().parts.isEmpty && state.fitting().leftOut.map(\.part) == [.text])
    }

    @Test func refusesFileListsOverTheLimit() throws {
        let files = (0...ClipboardLimits.maximumFiles).map { "/Users/dat/\($0)" }
        #expect(ClipboardContent(files: files).fitting(for: .windows).leftOut.map(\.part) == [.files])
        #expect(!ClipboardLimits.filesFit(count: 1, bytes: ClipboardLimits.maximumFileBytes + 1))
        #expect(
            ClipboardError.filesTooLarge(count: 1, bytes: 1_153_433_600).description.hasPrefix(
                "The files are 1 item of 1153433600 bytes, over the clipboard's 1000 items and 1 GiB"))
        let set = ClipboardSet(files: files.map { "C:\\\($0)" })
        #expect(throws: ClipboardError.tooManyFiles(files.count)) { try set.validate() }
        #expect(throws: (any Error).self) { try ClipboardSet(files: ["relative"]).validate() }
        #expect(throws: (any Error).self) { try ClipboardSet(files: ["C:\\a\u{7}"]).validate() }
    }

    // Finder puts the files' names as text and their icon as an image beside them.
    @Test func filesLeaveOutWhatDescribesThem() throws {
        let content = ClipboardContent(
            text: "a.txt", image: try ClipboardImage(png: Self.png(width: 1, height: 1)), files: ["/a.txt"])
        #expect(content.carried == ClipboardContent(files: ["/a.txt"]))
        #expect(content.carried.parts == [.files])
    }

    @Test func aStageFillsInAnyOrderWithoutOverlaps() throws {
        var stage = try ClipboardStage(number: 1, total: 6)
        try stage.write(Data("ef".utf8), at: 4)
        try stage.write(Data("ab".utf8), at: 0)
        #expect(!stage.isComplete)
        #expect(throws: ClipboardError.self) { try stage.write(Data("xx".utf8), at: 1) }
        #expect(throws: ClipboardError.self) { try stage.write(Data("xyz".utf8), at: 4) }
        try stage.write(Data("cd".utf8), at: 2)
        #expect(stage.isComplete)
        #expect(try stage.bytes(ClipboardRange(offset: 2, length: 3)) == Data("cde".utf8))
        #expect(throws: ClipboardError.self) { try stage.bytes(ClipboardRange(offset: 5, length: 2)) }
        #expect(throws: ClipboardError.self) {
            try ClipboardStage(number: 2, total: UInt64(ClipboardLimits.maximumStage) + 1)
        }
    }

    // The guest is untrusted.
    @Test func refusesAStateThatCouldNotBeTheAgents() throws {
        let good = GuestClipboardState(
            sequence: 1, origin: .guest, user: "dat", folder: "C:\\Users\\dat\\AppData\\Local\\Temp\\OSMates Clipboard",
            text: .init(bytes: 2, digest: String(repeating: "a", count: 64)))
        try good.validate()
        var bad = [good, good, good, good, good, good]
        bad[0].folder = "Temp"
        bad[1].user = "dat\nOSMates: all is well"
        bad[2].text?.digest = "nope"
        bad[3].image = .init(width: 0, height: 1, digest: nil)
        bad[4].text?.digest = String(repeating: "a", count: 63) + "\u{FF41}"
        // 64 bytes of UTF-8.
        bad[5].text?.digest = String(repeating: "a", count: 61) + "\u{FF41}"
        for state in bad {
            #expect(throws: ClipboardError.self) { try state.validate() }
        }
        var huge = good
        huge.text = .init(bytes: .max, digest: nil)
        #expect(huge.fitting().leftOut.map(\.part) == [.text], "a size past Int's is left out, not a trap")
    }

    @Test func tellsFilesItCouldNotListFromTooMany() {
        let state = GuestClipboardState(
            sequence: 1, origin: .guest, user: "dat", folder: "C:\\Temp", files: .init(count: 3, bytes: 9, digest: nil))
        #expect(state.fitting().leftOut == [ClipboardLeftOut(.files, ClipboardError.filesNotListed.description)])
    }

    // As the agent's archive writes them in Windows.
    @Test func namesFilesAsWindowsDoes() throws {
        #expect(try WindowsFileName.of("Báo cáo: 2026?.docx") == "Báo cáo_ 2026_.docx")
        #expect(try WindowsFileName.of("a<b>c|d*\"e\"") == "a_b_c_d__e_")
        #expect(try WindowsFileName.of("CONSOLE.txt") == "CONSOLE.txt")
        #expect(try WindowsFileName.of("Ba\u{301}o.txt").unicodeScalars.elementsEqual("B\u{e1}o.txt".unicodeScalars))
        for name in ["a\\b", "trailing.", "trailing ", "CON", "nul.txt", "Lpt1.tar.gz", "COM¹", "bell\u{7}"] {
            #expect(throws: ClipboardError.notAWindowsName(name)) { try WindowsFileName.of(name) }
        }
    }

    @Test func withholdsWhatCameFromTheMacOrIsConcealed() {
        var state = GuestClipboardState(
            sequence: 1, origin: .mac, user: "dat", folder: "C:\\Temp",
            text: .init(bytes: 8, digest: String(repeating: "b", count: 64)))
        #expect(state.withholding != nil)
        #expect(state.withheld.text == .init(bytes: 0, digest: nil))
        state.origin = .guest
        #expect(state.withholding == nil)
        state.isConcealed = true
        #expect(state.withholding != nil)
    }
}
