import Foundation
import OSMatesDomain

// Windows media as Microsoft's multi-edition ISO for Arm64, build 26300.9457 in English, holds it: Home, Home Single
// Language and Pro, and their WIM's header and image list, NAME and DISPLAYNAME included as the file has them.
public enum WindowsMediaSamples {
    public struct ListedImage: Sendable {
        public var index: Int
        public var editionID: String
        public var installationType = "Client"
        public var architecture = 12
        public var build = 26300
        public var revision = 9457
        public var languages = ["en-US"]
        public var defaultLanguage = "en-US"
        public var name: String

        public init(
            index: Int, editionID: String, installationType: String = "Client", architecture: Int = 12,
            build: Int = 26300, revision: Int = 9457, languages: [String] = ["en-US"],
            defaultLanguage: String = "en-US",
            name: String
        ) {
            self.index = index
            self.editionID = editionID
            self.installationType = installationType
            self.architecture = architecture
            self.build = build
            self.revision = revision
            self.languages = languages
            self.defaultLanguage = defaultLanguage
            self.name = name
        }

        public var image: WindowsImage {
            WindowsImage(
                index: index, editionID: editionID, installationType: installationType, architecture: architecture,
                build: build, revision: revision, languages: languages, defaultLanguage: defaultLanguage)
        }
    }

    public static let images26300: [ListedImage] = [
        ListedImage(index: 1, editionID: "Core", name: "Windows 11 Home"),
        ListedImage(index: 2, editionID: "CoreSingleLanguage", name: "Windows 11 Home Single Language"),
        ListedImage(index: 3, editionID: "Professional", name: "Windows 11 Pro"),
    ]

    public static let microsoft26300 = WindowsMedia(imageFile: .wim, images: images26300.map(\.image))

    // Pro in German, of the same build.
    public static let german26300 = WindowsMedia(
        imageFile: .wim,
        images: [
            ListedImage(
                index: 1, editionID: "Professional", languages: ["de-DE"], defaultLanguage: "de-DE",
                name: "Windows 11 Pro"
            ).image
        ])

    // Windows Server 2025's images as the list of Microsoft's evaluation ISO for x64, build 26100.1742, gives them:
    // Standard and Datacenter, each as Server Core and with the Desktop Experience, which share an edition ID.
    public static func server2025(architecture: Int = 9, build: Int = 26100, evaluation: Bool = true) -> [ListedImage] {
        let suffix = evaluation ? "Eval" : ""
        return [("ServerStandard", "SERVERSTANDARD"), ("ServerDatacenter", "SERVERDATACENTER")].enumerated().flatMap {
            offset, edition in
            [("Server Core", "CORE"), ("Server", "")].enumerated().map { second, type in
                ListedImage(
                    index: 2 * offset + second + 1, editionID: edition.0 + suffix, installationType: type.0,
                    architecture: architecture, build: build, revision: 1742,
                    name: "Windows Server 2025 \(edition.1)\(type.1)")
            }
        }
    }

    // The list as the WIM holds it: a WIM element of IMAGE elements, as install-26300.xml lays it out.
    public static func listText(_ images: [ListedImage]) -> String {
        var text = "<WIM><TOTALBYTES>7612933485</TOTALBYTES>"
        for image in images {
            text += "<IMAGE INDEX=\"\(image.index)\"><DIRCOUNT>33609</DIRCOUNT><FILECOUNT>146330</FILECOUNT>"
            text += "<WINDOWS><ARCH>\(image.architecture)</ARCH>"
            text += "<PRODUCTNAME>Microsoft&#174; Windows&#174; Operating System</PRODUCTNAME>"
            text += "<EDITIONID>\(image.editionID)</EDITIONID>"
            text += "<INSTALLATIONTYPE>\(image.installationType)</INSTALLATIONTYPE>"
            text += "<LANGUAGES>" + image.languages.map { "<LANGUAGE>\($0)</LANGUAGE>" }.joined()
            text += "<DEFAULT>\(image.defaultLanguage)</DEFAULT></LANGUAGES>"
            text += "<VERSION><MAJOR>10</MAJOR><MINOR>0</MINOR><BUILD>\(image.build)</BUILD>"
            text += "<SPBUILD>\(image.revision)</SPBUILD><SPLEVEL>0</SPLEVEL><BRANCH>ge_release</BRANCH></VERSION>"
            text += "<SYSTEMROOT>WINDOWS</SYSTEMROOT></WINDOWS>"
            text +=
                "<NAME>\(image.name)</NAME><DESCRIPTION>\(image.name)</DESCRIPTION><FLAGS>\(image.editionID)</FLAGS>"
            text += "<DISPLAYNAME>\(image.name)</DISPLAYNAME><DISPLAYDESCRIPTION>\(image.name)</DISPLAYDESCRIPTION>"
            text += "</IMAGE>"
        }
        return text + "</WIM>"
    }

    // UTF-16LE with its byte order mark, as the WIM's XML resource is.
    public static func list(_ text: String) -> Data {
        Data([0xFF, 0xFE])
            + text.utf16.reduce(into: Data()) { data, unit in
                data.append(UInt8(unit & 0xFF))
                data.append(UInt8(unit >> 8))
            }
    }

    public static func list(_ images: [ListedImage] = images26300) -> Data {
        list(listText(images))
    }

    // A WIM of a header and the list after it, as WIMHEADER_V1_PACKED and RESHDR_DISK_SHORT lay them out; `padding`
    // stands for the image's resources between them.
    public static func wim(
        list: Data = list(), magic: [UInt8] = Array("MSWIM".utf8) + [0, 0, 0], headerSize: UInt32 = 208,
        flags: UInt32 = 0x40082, parts: UInt16 = 1, listFlags: UInt8 = 0x02, listSize: UInt64? = nil,
        listOffset: UInt64? = nil, padding: Int = 64
    ) -> [UInt8] {
        var header = [UInt8](repeating: 0, count: WindowsImageFile.headerSize)
        header.replaceSubrange(0..<magic.count, with: magic)
        func put(_ value: UInt64, _ offset: Int, _ width: Int) {
            for index in 0..<width {
                header[offset + index] = UInt8(value >> (8 * UInt64(index)) & 0xFF)
            }
        }
        put(UInt64(headerSize), 8, 4)
        put(0x10D00, 12, 4)
        put(UInt64(flags), 16, 4)
        put(1, 40, 2)
        put(UInt64(parts), 42, 2)
        put(3, 44, 4)
        let offset = listOffset ?? UInt64(WindowsImageFile.headerSize + padding)
        put(listSize ?? UInt64(list.count), 72, 7)
        header[79] = listFlags
        put(offset, 80, 8)
        put(listSize ?? UInt64(list.count), 88, 8)
        return header + [UInt8](repeating: 0x42, count: padding) + [UInt8](list)
    }

    // Setup's boot files and an Arm64 install.wim, which the read before the copy takes, but not the boot image an
    // Arm64 PC's firmware boots from.
    public static let setupWithoutItsBootImage: [String: Data] = [
        "bootmgr.efi": Data(repeating: 1, count: 4096), "efi/boot/bootaa64.efi": Data(repeating: 2, count: 4096),
        "boot/bcd": Data(repeating: 3, count: 4096), "sources/boot.wim": Data(repeating: 4, count: 4096),
        "sources/install.wim": Data(wim()),
    ]

    // An ISO's UDF image holding the WIM as sources\install.wim.
    public static func iso(
        wim: [UInt8] = wim(), name: String = "install.wim", layout: SyntheticUDF.Layout = SyntheticUDF.Layout()
    ) -> [UInt8] {
        SyntheticUDF.windows(installImage: wim, name: name, layout: layout).bytes
    }
}
