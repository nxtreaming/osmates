import Foundation

// The header and image list of a WIM or ESD file, as Microsoft's Windows Imaging File Format white paper 1.1 gives
// them: a 208-byte header whose rhXmlData names an uncompressed UTF-16 XML resource listing the images.
public enum WindowsImageFile {
    public static let headerSize = 208
    public static let maximumListSize = 16 << 20
    public static let maximumImages = 64
    public static let maximumLanguages = 64
    static let magic: [UInt8] = Array("MSWIM".utf8) + [0, 0, 0]
    static let headerSpanned: UInt32 = 0x08
    static let resourceCompressed: UInt8 = 0x04

    // The list's bytes in the file.
    public static func header(_ bytes: Data, fileSize: UInt64) throws(WindowsMediaProblem) -> Range<UInt64> {
        let header = [UInt8](bytes)
        guard header.count >= headerSize, Array(header[0..<8]) == magic,
            UDFVolume.read32(header, 8) == UInt32(headerSize)
        else { throw .unreadableImageList(.header) }
        let flags = UDFVolume.read32(header, 16)
        let totalParts = UDFVolume.read16(header, 42)
        guard flags & headerSpanned == 0, totalParts <= 1 else { throw .splitImage }
        // RESHDR_DISK_SHORT: seven bytes of size, a byte of flags, then the offset.
        let size = UDFVolume.read64(header, 72) & 0x00FF_FFFF_FFFF_FFFF
        let resourceFlags = header[79]
        let offset = UDFVolume.read64(header, 80)
        guard resourceFlags & resourceCompressed == 0 else { throw .unreadableImageList(.compressed) }
        guard size <= UInt64(maximumListSize) else { throw .unreadableImageList(.tooLarge) }
        guard size >= 2, offset <= fileSize, size <= fileSize - offset else { throw .unreadableImageList(.header) }
        return offset..<offset + size
    }

    // The images the list names, with what OSMates keeps of each.
    public static func images(fromList data: Data) throws(WindowsMediaProblem) -> [WindowsImage] {
        guard data.count <= maximumListSize else { throw .unreadableImageList(.tooLarge) }
        guard data.count >= 2, data.count % 2 == 0, data.prefix(2) == Data([0xFF, 0xFE]),
            let text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian)
        else { throw .unreadableImageList(.encoding) }
        // XMLParser resolves no external entity; a list has no declarations at all.
        if text.range(of: "<!DOCTYPE", options: .caseInsensitive) != nil
            || text.range(of: "<!ENTITY", options: .caseInsensitive) != nil
        {
            throw .unreadableImageList(.declaration)
        }
        let reader = ImageListReader()
        let parser = XMLParser(data: Data(text.utf8))
        parser.shouldResolveExternalEntities = false
        parser.delegate = reader
        guard parser.parse(), reader.problem == nil else {
            throw .unreadableImageList(reader.problem ?? .malformed)
        }
        return try reader.images.map { image throws(WindowsMediaProblem) in
            guard let index = image.index, let architecture = image.architecture, let build = image.build,
                let editionID = image.editionID
            else { throw .unreadableImageList(.missingField) }
            return WindowsImage(
                index: index, editionID: editionID, installationType: image.installationType,
                architecture: architecture, build: build, revision: image.revision, languages: image.languages,
                defaultLanguage: image.defaultLanguage)
        }
    }

    // Edition IDs, installation types and language tags are kept only as plain letters, digits and hyphens.
    public static func isPlain(_ text: String) -> Bool {
        (1...64).contains(text.utf8.count)
            && text.utf8.allSatisfy {
                $0 == UInt8(ascii: "-") || (0x30...0x39).contains($0) || (0x41...0x5A).contains($0)
                    || (0x61...0x7A).contains($0)
            }
    }

    // Installation types are plain too, but for Windows Server's Server Core (ADR-0207).
    public static func isInstallationType(_ text: String) -> Bool {
        isPlain(text) || text == "Server Core"
    }

    static func number(_ text: String) -> Int? {
        guard (1...9).contains(text.utf8.count), text.utf8.allSatisfy({ (0x30...0x39).contains($0) }) else {
            return nil
        }
        return Int(text)
    }
}

// What a list says of one image; NAME and DISPLAYNAME are never read.
private struct ListedImage {
    var index: Int?
    var editionID: String?
    var installationType: String?
    var architecture: Int?
    var build: Int?
    var revision: Int?
    var languages: [String] = []
    var defaultLanguage: String?
}

private final class ImageListReader: NSObject, XMLParserDelegate {
    var images: [ListedImage] = []
    var problem: WindowsImageListProblem?
    private var path: [String] = []
    private var text = ""

    func parser(
        _ parser: XMLParser, didStartElement name: String, namespaceURI: String?, qualifiedName: String?,
        attributes: [String: String] = [:]
    ) {
        path.append(name)
        text = ""
        guard path == ["WIM", "IMAGE"] else { return }
        guard images.count < WindowsImageFile.maximumImages else { return stop(parser, .tooMany) }
        guard let index = attributes["INDEX"].flatMap(WindowsImageFile.number), index > 0 else {
            return stop(parser, .missingField)
        }
        images.append(ListedImage(index: index))
    }

    func parser(_ parser: XMLParser, foundCharacters string: String) {
        guard path.count >= 4, path[0] == "WIM", path[1] == "IMAGE", path[2] == "WINDOWS" else { return }
        guard text.utf8.count + string.utf8.count <= 256 else { return stop(parser, .invalidField) }
        text += string
    }

    func parser(_ parser: XMLParser, didEndElement name: String, namespaceURI: String?, qualifiedName: String?) {
        defer {
            path.removeLast()
            text = ""
        }
        guard path.count >= 4, path[0] == "WIM", path[1] == "IMAGE", path[2] == "WINDOWS", !images.isEmpty else {
            return
        }
        let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let last = images.count - 1
        switch Array(path.dropFirst(3)) {
        case ["ARCH"]:
            guard let number = WindowsImageFile.number(value) else { return stop(parser, .invalidField) }
            images[last].architecture = number
        case ["EDITIONID"]:
            guard WindowsImageFile.isPlain(value) else { return stop(parser, .invalidField) }
            images[last].editionID = value
        case ["INSTALLATIONTYPE"]:
            guard WindowsImageFile.isInstallationType(value) else { return stop(parser, .invalidField) }
            images[last].installationType = value
        case ["VERSION", "BUILD"]:
            guard let number = WindowsImageFile.number(value) else { return stop(parser, .invalidField) }
            images[last].build = number
        case ["VERSION", "SPBUILD"]:
            guard let number = WindowsImageFile.number(value) else { return stop(parser, .invalidField) }
            images[last].revision = number
        case ["LANGUAGES", "LANGUAGE"]:
            guard WindowsImageFile.isPlain(value) else { return stop(parser, .invalidField) }
            // Only a tag [MS-LCID] lists is kept, in its spelling there: no word of the file reaches a surface.
            guard let tag = WindowsLocales.listed(value) else { return }
            guard images[last].languages.count < WindowsImageFile.maximumLanguages else {
                return stop(parser, .tooMany)
            }
            images[last].languages.append(tag)
        case ["LANGUAGES", "DEFAULT"]:
            guard WindowsImageFile.isPlain(value) else { return stop(parser, .invalidField) }
            images[last].defaultLanguage = WindowsLocales.listed(value)
        default:
            break
        }
    }

    func parser(_ parser: XMLParser, parseErrorOccurred error: any Error) {
        if problem == nil {
            problem = .malformed
        }
    }

    private func stop(_ parser: XMLParser, _ problem: WindowsImageListProblem) {
        if self.problem == nil {
            self.problem = problem
        }
        parser.abortParsing()
    }
}

// One image of a WIM, as OSMates keeps it: no text from the file other than plain edition IDs and listed language tags.
public struct WindowsImage: Codable, Hashable, Sendable {
    public var index: Int
    public var editionID: String
    public var installationType: String?
    // PROCESSOR_ARCHITECTURE: 12 is Arm64, 9 x64.
    public var architecture: Int
    public var build: Int
    public var revision: Int?
    public var languages: [String]
    public var defaultLanguage: String?

    public static let arm64 = 12

    public init(
        index: Int, editionID: String, installationType: String? = "Client", architecture: Int = arm64,
        build: Int, revision: Int? = nil, languages: [String], defaultLanguage: String? = nil
    ) {
        self.index = index
        self.editionID = editionID
        self.installationType = installationType
        self.architecture = architecture
        self.build = build
        self.revision = revision
        self.languages = languages
        self.defaultLanguage = defaultLanguage
    }

    public var isClient: Bool {
        installationType?.caseInsensitiveCompare("Client") == .orderedSame
    }

    // Microsoft's Windows Server edition IDs start with Server, as ServerStandard and ServerDatacenterEval do, for
    // Server Core and the Desktop Experience alike. Windows Enterprise multi-session's ServerRdsh is a client
    // (ADR-0207).
    public var isServer: Bool {
        editionID.lowercased().hasPrefix("server") && !isClient
    }

    public var isInstallable: Bool {
        isClient && architecture == Self.arm64 && build >= WindowsInstallation.minimumBuild
            && WindowsEdition.names[editionID] != nil && !languages.isEmpty
    }

    // BUILD.SPBUILD, as Windows names its version.
    public var version: String {
        revision.map { "\(build).\($0)" } ?? "\(build)"
    }

    // The language Setup shows unless another is chosen.
    public var language: String? {
        defaultLanguage.flatMap { tag in languages.first { $0.caseInsensitiveCompare(tag) == .orderedSame } }
            ?? languages.first
    }

    private static func isListed(_ tag: String) -> Bool {
        WindowsLocales.listed(tag) == tag
    }

    private enum CodingKeys: String, CodingKey {
        case index, editionID, installationType, architecture, build, revision, languages, defaultLanguage
    }

    // A child's line is checked again as the parser checks the list.
    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        index = try container.decode(Int.self, forKey: .index)
        editionID = try container.decode(String.self, forKey: .editionID)
        installationType = try container.decodeIfPresent(String.self, forKey: .installationType)
        architecture = try container.decode(Int.self, forKey: .architecture)
        build = try container.decode(Int.self, forKey: .build)
        revision = try container.decodeIfPresent(Int.self, forKey: .revision)
        languages = try container.decode([String].self, forKey: .languages)
        defaultLanguage = try container.decodeIfPresent(String.self, forKey: .defaultLanguage)
        let numbers = 0...999_999_999
        guard numbers.contains(index), index > 0, numbers.contains(architecture), numbers.contains(build),
            revision.map(numbers.contains) ?? true, WindowsImageFile.isPlain(editionID),
            installationType.map(WindowsImageFile.isInstallationType) ?? true,
            languages.count <= WindowsImageFile.maximumLanguages, languages.allSatisfy(Self.isListed),
            defaultLanguage.map(Self.isListed) ?? true
        else {
            throw DecodingError.dataCorrupted(
                DecodingError.Context(codingPath: decoder.codingPath, debugDescription: "an image out of bounds"))
        }
    }
}

// Why an image list cannot be read, in OSMates' words.
public enum WindowsImageListProblem: String, Codable, Hashable, Sendable, CaseIterable {
    case header, compressed, encoding, declaration, malformed, tooLarge, tooMany, missingField, invalidField

    public var words: String {
        switch self {
        case .header: "its header is not a WIM header"
        case .compressed: "its image list is compressed"
        case .encoding: "its image list is not UTF-16 text"
        case .declaration: "its image list declares a document type or entities"
        case .malformed: "its image list is not well-formed XML"
        case .tooLarge: "its image list is larger than \(WindowsImageFile.maximumListSize >> 20) MiB"
        case .tooMany: "its image list names more than \(WindowsImageFile.maximumImages) images or languages"
        case .missingField: "an image in its list has no index, edition, architecture or build"
        case .invalidField: "an image in its list has an edition, type, language or number OSMates does not take"
        }
    }
}
