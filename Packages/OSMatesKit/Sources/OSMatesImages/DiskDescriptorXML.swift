import Foundation
import OSMatesDomain

// A .hdd folder's DiskDescriptor.xml by QEMU's interop document of the disk descriptor, from an untrusted file within
// the bounds of ADR-0117: the disk's size, its one storage's images, and the snapshot chain from the top to the root.
// The root element's name is neither read nor written.
struct DiskDescriptorXML: Equatable {
    enum ImageType: Equatable {
        case plain
        case expanding
    }

    struct Image: Equatable {
        var guid: UUID
        var type: ImageType
        var file: String
    }

    static let fileName = "DiskDescriptor.xml"
    static let largestFile = 1 << 20
    static let deepestNesting = 16
    static let mostElements = 10_000
    static let mostImages = 256
    static let deepestChain = 256
    static let predefinedTop = UUID(uuidString: "5FBAABE3-6958-40FF-92A7-860E329AAB41")
    static let backup = UUID(uuidString: "704718E1-2314-44C8-9087-D78ED36B0F4E")
    static let none = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0))

    var size: UInt64
    var blockSize: UInt32
    // Top first.
    var chain: [Image]
    var encrypted: Bool

    init(_ data: Data) throws(ImportProblem) {
        guard data.count <= Self.largestFile else { throw .malformed(.diskDescriptor) }
        // A document type could declare entities; none is taken, and the check sees it only in UTF-8.
        guard Self.isUTF8(data), data.range(of: Data("<!DOCTYPE".utf8)) == nil else {
            throw .malformed(.diskDescriptor)
        }
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.shouldResolveExternalEntities = false
        parser.shouldProcessNamespaces = false
        parser.delegate = reader
        guard parser.parse(), !reader.refused else { throw .malformed(.diskDescriptor) }
        guard reader.storages == 1 else {
            throw reader.storages > 1 ? .unsupported(.splitStorage) : .malformed(.diskDescriptor)
        }
        guard reader.padding == 0 else { throw .unsupported(.paddedImage) }
        guard let sectors = reader.diskSize, sectors > 0, sectors <= SparseFileWriter.largestDisk / 512 else {
            throw reader.diskSize.map { .tooLarge($0 &* 512) } ?? .malformed(.diskDescriptor)
        }
        guard reader.start == 0, reader.end == sectors, let blockSize = reader.blockSize,
            (1...ExpandingImage.largestCluster).contains(blockSize)
        else { throw .malformed(.diskDescriptor) }
        var images: [UUID: Image] = [:]
        for image in reader.images {
            guard let guid = image.guid, let file = image.file, !file.isEmpty, images[guid] == nil else {
                throw .malformed(.diskDescriptor)
            }
            let type: ImageType
            switch image.type {
            case "Plain": type = .plain
            case "Compressed": type = .expanding
            default: throw .malformed(.diskDescriptor)
            }
            images[guid] = Image(guid: guid, type: type, file: file)
        }
        var parents: [UUID: UUID] = [:]
        for shot in reader.shots {
            guard let guid = shot.guid, let parent = shot.parent, parents[guid] == nil else {
                throw .malformed(.diskDescriptor)
            }
            parents[guid] = parent
        }
        let top: UUID
        if let named = reader.topGUID {
            top = named
        } else if let predefined = Self.predefinedTop, images[predefined] != nil {
            top = predefined
        } else if images.count == 1, let only = images.keys.first {
            top = only
        } else {
            throw .malformed(.diskDescriptor)
        }
        guard top != Self.backup else { throw .malformed(.diskDescriptor) }
        var chain: [Image] = []
        var seen: Set<UUID> = []
        var current = top
        while current != Self.none {
            guard seen.insert(current).inserted, chain.count < Self.deepestChain, let image = images[current] else {
                throw .malformed(.chain)
            }
            chain.append(image)
            guard let parent = parents[current] else {
                guard parents.isEmpty, images.count == 1 else { throw .malformed(.chain) }
                break
            }
            current = parent
        }
        size = sectors * 512
        self.blockSize = blockSize
        self.chain = chain
        encrypted = reader.encrypted
    }

    // XML holds no NUL, so one means UTF-16 or UTF-32, as a byte order mark does; a declaration names UTF-8 or none.
    static func isUTF8(_ data: Data) -> Bool {
        let body = data.starts(with: [0xEF, 0xBB, 0xBF]) ? data.dropFirst(3) : data[...]
        guard body.first == UInt8(ascii: "<"), !body.contains(0) else { return false }
        guard body.starts(with: Data("<?xml".utf8)), let end = body.range(of: Data("?>".utf8)) else { return true }
        let declaration = String(decoding: body[..<end.lowerBound], as: UTF8.self)
        guard declaration.contains("encoding") else { return true }
        guard let named = declaration.firstMatch(of: /encoding\s*=\s*["']([A-Za-z0-9._-]+)["']/) else { return false }
        return ["utf-8", "utf8", "us-ascii"].contains(named.1.lowercased())
    }

    // XMLParser's delegate, which counts and keeps only what the chain needs, and stops at any declaration of a
    // document type.
    private final class Reader: NSObject, XMLParserDelegate {
        struct PartialImage {
            var guid: UUID?
            var type: String?
            var file: String?
        }

        struct PartialShot {
            var guid: UUID?
            var parent: UUID?
        }

        var path: [String] = []
        var elements = 0
        var text = ""
        var refused = false
        var diskSize: UInt64?
        var padding: UInt64 = 0
        var start: UInt64?
        var end: UInt64?
        var blockSize: UInt32?
        var storages = 0
        var images: [PartialImage] = []
        var shots: [PartialShot] = []
        var topGUID: UUID?
        var encrypted = false

        func parser(
            _ parser: XMLParser, didStartElement elementName: String, namespaceURI: String?, qualifiedName: String?,
            attributes: [String: String] = [:]
        ) {
            elements += 1
            guard elements <= DiskDescriptorXML.mostElements, path.count < DiskDescriptorXML.deepestNesting else {
                refuse(parser)
                return
            }
            path.append(elementName)
            text = ""
            switch Array(path.dropFirst()) {
            case ["StorageData", "Storage"]: storages += 1
            case ["StorageData", "Storage", "Image"]:
                images.append(PartialImage())
                if images.count > DiskDescriptorXML.mostImages { refuse(parser) }
            case ["Snapshots", "Shot"]:
                shots.append(PartialShot())
                if shots.count > DiskDescriptorXML.mostImages { refuse(parser) }
            default: break
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard text.utf8.count + string.utf8.count <= 4096 else {
                refuse(parser)
                return
            }
            text += string
        }

        func parser(
            _ parser: XMLParser, didEndElement elementName: String, namespaceURI: String?, qualifiedName: String?
        ) {
            let value = text.trimmingCharacters(in: .whitespacesAndNewlines)
            let number = value.isASCIIDigits() ? UInt64(value) : nil
            let inside = Array(path.dropFirst())
            if inside.count >= 2, inside[0] == "Disk_Parameters", inside[1] == "Encryption", !value.isEmpty,
                Self.guid(value) != DiskDescriptorXML.none
            {
                encrypted = true
            }
            switch inside {
            case ["Disk_Parameters", "Disk_size"]: diskSize = number
            case ["Disk_Parameters", "Padding"]: padding = number ?? 1
            case ["StorageData", "Storage", "Start"]: start = number
            case ["StorageData", "Storage", "End"]: end = number
            case ["StorageData", "Storage", "Blocksize"]: blockSize = number.flatMap { UInt32(exactly: $0) }
            case ["StorageData", "Storage", "Image", "GUID"]: setImage { $0.guid = Self.guid(value) }
            case ["StorageData", "Storage", "Image", "Type"]: setImage { $0.type = value }
            case ["StorageData", "Storage", "Image", "File"]: setImage { $0.file = value }
            case ["Snapshots", "TopGUID"]: topGUID = Self.guid(value)
            case ["Snapshots", "Shot", "GUID"]: setShot { $0.guid = Self.guid(value) }
            case ["Snapshots", "Shot", "ParentGUID"]: setShot { $0.parent = Self.guid(value) }
            default: break
            }
            path.removeLast()
            text = ""
        }

        private func setImage(_ change: (inout PartialImage) -> Void) {
            guard !images.isEmpty else { return }
            change(&images[images.count - 1])
        }

        private func setShot(_ change: (inout PartialShot) -> Void) {
            guard !shots.isEmpty else { return }
            change(&shots[shots.count - 1])
        }

        func parser(_ parser: XMLParser, foundInternalEntityDeclarationWithName name: String, value: String?) {
            refuse(parser)
        }

        func parser(
            _ parser: XMLParser, foundExternalEntityDeclarationWithName name: String, publicID: String?,
            systemID: String?
        ) {
            refuse(parser)
        }

        func parser(
            _ parser: XMLParser, foundUnparsedEntityDeclarationWithName name: String, publicID: String?,
            systemID: String?, notationName: String?
        ) {
            refuse(parser)
        }

        func parser(_ parser: XMLParser, foundElementDeclarationWithName elementName: String, model: String) {
            refuse(parser)
        }

        func parser(
            _ parser: XMLParser, foundAttributeDeclarationWithName attributeName: String,
            forElement elementName: String,
            type: String?, defaultValue: String?
        ) {
            refuse(parser)
        }

        func parser(
            _ parser: XMLParser, foundNotationDeclarationWithName name: String, publicID: String?, systemID: String?
        ) {
            refuse(parser)
        }

        private func refuse(_ parser: XMLParser) {
            refused = true
            parser.abortParsing()
        }

        // A GUID in braces.
        static func guid(_ text: String) -> UUID? {
            guard text.count == 38, text.first == "{", text.last == "}" else { return nil }
            return UUID(uuidString: String(text.dropFirst().dropLast()))
        }
    }
}
