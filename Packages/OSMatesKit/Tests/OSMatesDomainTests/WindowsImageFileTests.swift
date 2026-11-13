import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

@Suite struct WindowsImageFileTests {
    typealias Samples = WindowsMediaSamples
    typealias Listed = WindowsMediaSamples.ListedImage

    func header(_ wim: [UInt8]) throws(WindowsMediaProblem) -> Range<UInt64> {
        try WindowsImageFile.header(Data(wim.prefix(WindowsImageFile.headerSize)), fileSize: UInt64(wim.count))
    }

    func media(_ images: [Listed]) throws(WindowsMediaProblem) -> WindowsMedia {
        let iso = Samples.iso(wim: Samples.wim(list: Samples.list(images)))
        return try WindowsMedia.read(size: UInt64(iso.count), read: iso.udfRead)
    }

    @Test func aHeaderGivesItsList() throws {
        let wim = Samples.wim()
        let range = try header(wim)
        #expect(range == 272..<UInt64(wim.count))
        #expect(Data(wim[Int(range.lowerBound)..<Int(range.upperBound)]) == Samples.list())
    }

    @Test func refusesHeadersItCannotRead() {
        #expect(throws: WindowsMediaProblem.unreadableImageList(.header)) {
            try header(Samples.wim(magic: Array("MSWIX".utf8) + [0, 0, 0]))
        }
        #expect(throws: WindowsMediaProblem.unreadableImageList(.header)) { try header(Samples.wim(headerSize: 200)) }
        #expect(throws: WindowsMediaProblem.splitImage) { try header(Samples.wim(parts: 2)) }
        #expect(throws: WindowsMediaProblem.splitImage) { try header(Samples.wim(flags: 0x40082 | 0x08)) }
        #expect(throws: WindowsMediaProblem.unreadableImageList(.compressed)) {
            try header(Samples.wim(listFlags: 0x02 | 0x04))
        }
        #expect(throws: WindowsMediaProblem.unreadableImageList(.tooLarge)) {
            try header(Samples.wim(listSize: 17 << 20))
        }
        #expect(throws: WindowsMediaProblem.unreadableImageList(.header)) {
            try header(Samples.wim(listOffset: 1 << 40))
        }
        #expect(throws: WindowsMediaProblem.unreadableImageList(.header)) {
            try WindowsImageFile.header(Data(repeating: 1, count: 100), fileSize: 100)
        }
    }

    // NAME and DISPLAYNAME are never kept: the edition comes from its ID.
    @Test func readsMicrosoftsList() throws {
        let images = try WindowsImageFile.images(fromList: Samples.list())
        #expect(images.map(\.editionID) == ["Core", "CoreSingleLanguage", "Professional"])
        #expect(images.allSatisfy { $0.architecture == 12 && $0.version == "26300.9457" && $0.language == "en-US" })
        #expect(images.map(\.index) == [1, 2, 3])
        #expect(images == Samples.microsoft26300.images)
        let encoded = String(decoding: try JSONEncoder().encode(images), as: UTF8.self)
        #expect(!encoded.contains("Windows 11"))
    }

    @Test func saysWhyMediaCannotInstall() {
        #expect(throws: WindowsMediaProblem.architecture(9, evaluation: false)) {
            try media([Listed(index: 1, editionID: "Professional", architecture: 9, name: "Windows 11 Pro")])
        }
        #expect(throws: WindowsMediaProblem.architecture(9, evaluation: true)) {
            try media([Listed(index: 1, editionID: "EnterpriseEval", architecture: 9, name: "Windows 11 Enterprise")])
        }
        #expect(throws: WindowsMediaProblem.build(22631)) {
            try media([Listed(index: 1, editionID: "Professional", build: 22631, name: "Windows 11 Pro")])
        }
        #expect(throws: WindowsMediaProblem.noClientEdition) {
            try media([Listed(index: 1, editionID: "ServerRdsh", name: "Windows 11 Enterprise multi-session")])
        }
        #expect(throws: WindowsMediaProblem.windowsServer(12, evaluation: false)) {
            try media([
                Listed(
                    index: 1, editionID: "ServerDatacenter", installationType: "Server", name: "Windows Server")
            ])
        }
    }

    @Test func readsWindowsServersList() throws {
        let images = try WindowsImageFile.images(fromList: Samples.list(Samples.server2025()))
        #expect(
            images.map(\.editionID) == [
                "ServerStandardEval", "ServerStandardEval", "ServerDatacenterEval", "ServerDatacenterEval",
            ])
        #expect(images.map(\.installationType) == ["Server Core", "Server", "Server Core", "Server"])
        #expect(images.allSatisfy { $0.isServer && !$0.isClient && !$0.isInstallable && $0.version == "26100.1742" })
    }

    // Windows Server is refused as itself whatever its processor, build or evaluation, until Microsoft publishes it
    // for Arm (ADR-0207).
    @Test func refusesWindowsServer() {
        #expect(throws: WindowsMediaProblem.windowsServer(9, evaluation: true)) { try media(Samples.server2025()) }
        #expect(throws: WindowsMediaProblem.windowsServer(9, evaluation: false)) {
            try media(Samples.server2025(evaluation: false))
        }
        #expect(throws: WindowsMediaProblem.windowsServer(12, evaluation: false)) {
            try media(Samples.server2025(architecture: 12, build: 29683, evaluation: false))
        }
        #expect(throws: WindowsMediaProblem.windowsServer(12, evaluation: true)) {
            try media(Samples.server2025(architecture: 12, build: 20348))
        }
    }

    @Test func tellsWindowsServerFromAClientByItsEditionID() {
        func image(_ editionID: String, _ type: String?) -> WindowsImage {
            WindowsImage(index: 1, editionID: editionID, installationType: type, build: 26100, languages: ["en-US"])
        }
        #expect(image("ServerStandard", "Server Core").isServer)
        #expect(image("ServerDatacenterEval", "Server").isServer)
        #expect(image("ServerTurbine", "Server").isServer)
        #expect(image("serverdatacenter", nil).isServer)
        #expect(!image("ServerRdsh", "Client").isServer)
        #expect(!image("Professional", "Client").isServer)
        #expect(!image("Professional", "Server").isServer)
        #expect(image("Professional", "Client").isInstallable && !image("ServerStandard", "Server").isInstallable)
    }

    // Server Core is the one spaced type kept; any other text with a space stops the list.
    @Test func keepsServerCoreAloneOfSpacedTypes() throws {
        let core = Samples.listText([
            Listed(index: 1, editionID: "ServerStandard", installationType: "Server Core", name: "Windows Server")
        ])
        #expect(try WindowsImageFile.images(fromList: Samples.list(core))[0].installationType == "Server Core")
        for type in ["Server  Core", "Visit example com"] {
            let text = core.replacingOccurrences(of: ">Server Core<", with: ">\(type)<")
            #expect(throws: WindowsMediaProblem.unreadableImageList(.invalidField), "\(type)") {
                try WindowsImageFile.images(fromList: Samples.list(text))
            }
        }
        let line = try JSONEncoder().encode(
            WindowsImage(
                index: 1, editionID: "ServerStandard", installationType: "Server Core", build: 26100,
                languages: ["en-US"]))
        #expect(try JSONDecoder().decode(WindowsImage.self, from: line).installationType == "Server Core")
        let edited = String(decoding: line, as: UTF8.self).replacingOccurrences(of: "Server Core", with: "Call us now")
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(WindowsImage.self, from: Data(edited.utf8)) }
    }

    @Test func refusesListsItCannotRead() {
        func refuses(_ text: String, _ problem: WindowsImageListProblem) {
            #expect(throws: WindowsMediaProblem.unreadableImageList(problem), "\(text.prefix(40))") {
                try WindowsImageFile.images(fromList: Samples.list(text))
            }
        }
        refuses("<WIM><IMAGE INDEX=\"1\">", .malformed)
        refuses(
            "<!DOCTYPE WIM [<!ENTITY a \"aaaa\">]><WIM>&a;</WIM>", .declaration)
        let one = Samples.listText([Samples.images26300[2]])
        refuses(
            one.replacingOccurrences(of: "<EDITIONID>Professional", with: "<EDITIONID>Pro fessional"), .invalidField)
        refuses(
            one.replacingOccurrences(
                of: "<EDITIONID>Professional", with: "<EDITIONID>" + String(repeating: "a", count: 65)),
            .invalidField)
        refuses(one.replacingOccurrences(of: "<LANGUAGE>en-US", with: "<LANGUAGE>en&lt;US"), .invalidField)
        refuses(one.replacingOccurrences(of: "<ARCH>12</ARCH>", with: ""), .missingField)
        let many = (1...65).map { Listed(index: $0, editionID: "Professional", name: "Windows 11 Pro") }
        refuses(Samples.listText(many), .tooMany)
        #expect(throws: WindowsMediaProblem.unreadableImageList(.encoding)) {
            try WindowsImageFile.images(fromList: Data(one.utf8))
        }
    }

    // osmatesd checks the child's line as the parser checks the list.
    @Test func aLineOutOfBoundsFailsDecoding() throws {
        let line = try JSONEncoder().encode(WindowsMediaReading.media(Samples.microsoft26300))
        #expect(try JSONDecoder().decode(WindowsMediaReading.self, from: line) == .media(Samples.microsoft26300))
        let edited = String(decoding: line, as: UTF8.self).replacingOccurrences(of: "\"Core\"", with: "\"Co re\"")
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(WindowsMediaReading.self, from: Data(edited.utf8))
        }
        let many = WindowsMedia(
            imageFile: .wim,
            images: (1...65).map { WindowsImage(index: $0, editionID: "Professional", build: 26300, languages: []) })
        let tooMany = try JSONEncoder().encode(WindowsMediaReading.media(many))
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(WindowsMediaReading.self, from: tooMany) }
    }

    // A reason the library gives after the copy, with its text, never comes from the child.
    @Test func aChildGivesOnlyTheReadersReasons() throws {
        func decodes(_ reading: WindowsMediaReading) throws -> Bool {
            let line = try JSONEncoder().encode(reading)
            return (try? JSONDecoder().decode(WindowsMediaReading.self, from: line)) == reading
        }
        #expect(try decodes(.unsuitable(.notUDF)))
        #expect(try decodes(.unsuitable(.build(22631))))
        #expect(try decodes(.unsuitable(.architecture(9, evaluation: true))))
        #expect(try !decodes(.unsuitable(.missingSetupFile("Click here: example.com"))))
        #expect(try !decodes(.unsuitable(.setupDidNotStart("Call 555-0100"))))
        #expect(try !decodes(.unsuitable(.lacksEdition("Professional", language: "en-US"))))
        #expect(try !decodes(.unsuitable(.build(-1))))
        #expect(try decodes(.unsuitable(.windowsServer(12, evaluation: false))))
        #expect(try !decodes(.unsuitable(.windowsServer(-1, evaluation: true))))
    }

    // A tag [MS-LCID] does not list is dropped, and an image left with none installs nothing.
    @Test func keepsOnlyListedLanguages() throws {
        let images = try WindowsImageFile.images(
            fromList: Samples.list([
                Listed(
                    index: 1, editionID: "Professional", languages: ["EN-us", "Visit-example-com"],
                    defaultLanguage: "Visit-example-com", name: "Windows 11 Pro"),
                Listed(
                    index: 2, editionID: "Core", languages: ["Call-now"], defaultLanguage: "Call-now",
                    name: "Windows 11 Home"),
            ]))
        #expect(images[0].languages == ["en-US"] && images[0].defaultLanguage == nil && images[0].language == "en-US")
        #expect(images[0].isInstallable)
        #expect(images[1].languages.isEmpty && !images[1].isInstallable)
        let line = try JSONEncoder().encode(
            WindowsImage(index: 1, editionID: "Core", build: 26300, languages: ["xx-YY"]))
        #expect(throws: DecodingError.self) { try JSONDecoder().decode(WindowsImage.self, from: line) }
    }

    @Test func readsTheMediaThroughItsVolume() throws {
        let iso = Samples.iso()
        let media = try WindowsMedia.read(size: UInt64(iso.count), read: iso.udfRead)
        #expect(media == Samples.microsoft26300 && media.version == "26300.9457" && media.languages == ["en-US"])
        let esd = Samples.iso(name: "install.esd")
        #expect(try WindowsMedia.read(size: UInt64(esd.count), read: esd.udfRead).imageFile == .esd)
        let split = Samples.iso(name: "install.swm")
        #expect(throws: WindowsMediaProblem.splitImage) {
            try WindowsMedia.read(size: UInt64(split.count), read: split.udfRead)
        }
        let none = SyntheticUDF(root: [.file("setup.exe", [1])]).bytes
        #expect(throws: WindowsMediaProblem.noWindowsImage) {
            try WindowsMedia.read(size: UInt64(none.count), read: none.udfRead)
        }
        #expect(throws: WindowsMediaProblem.notUDF) {
            try WindowsMedia.read(size: 1 << 20, read: [UInt8](repeating: 0, count: 1 << 20).udfRead)
        }
    }
}
