import Foundation
import OSMatesTesting
import Synchronization

@testable import OSMatesDomain

// A handed ISO's UDF volume as the reader child reads it: Microsoft's layout, or a variant of its file entries, with
// patches in the recognition sequence, the anchor, the volume descriptors and the partition's blocks, at the image's
// size or cut short. Every file it finds reads within its size (ADR-0103, ADR-0115).
enum UDFFuzz {
    static let layouts: [SyntheticUDF.Layout] = [
        SyntheticUDF.Layout(),
        SyntheticUDF.Layout(extended: true, descriptors: .long, extentSize: 4096),
        SyntheticUDF.Layout(extentSize: 2048, descriptorsPerBlock: 3, unrecorded: [1]),
    ]

    struct Built {
        var image: [UInt8]
        var regions: [Range<Int>]
    }

    static let partitionStart = 320 * SyntheticUDF.blockSize

    static let built: [Built] = layouts.map { layout in
        let image = WindowsMediaSamples.iso(layout: layout)
        let block = SyntheticUDF.blockSize
        let partitionEnd = image.count - 300 * block
        return Built(
            image: image,
            regions: [
                16 * block..<16 * block + 7, 17 * block..<17 * block + 7, 18 * block..<18 * block + 7,
                19 * block..<19 * block + 7, 256 * block..<256 * block + 32, 257 * block..<257 * block + 200,
                258 * block..<258 * block + 460, 259 * block..<259 * block + 16, partitionStart..<partitionEnd,
            ])
    }

    static let target = FuzzTarget(
        name: "udf", maximumSize: 2048,
        words: [0, 1, 2, 3, 4, 5, 6, 8, 256, 257, 258, 261, 266, 2048, 0x3FFF_FFFF, 0xC000_0000, UInt64(UInt32.max)],
        tokens: [[0x01, 0x01], [0x05, 0x01], [0x06, 0x01], [0x08, 0x01], [0x00, 0x01], [0x05, 0x01]]
            + ["BEA01", "NSR02", "NSR03", "TEA01", "CD001"].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let made = built[input.choice(built.count)]
        let cut = input.flag() ? Int(input.integer(UInt32.self)) % made.image.count : made.image.count
        var image = made.image
        input.patch(&image, regions: made.regions)
        image = Array(image.prefix(cut))
        guard let volume = try? UDFVolume(size: UInt64(image.count), read: image.udfRead) else { return }
        for path in [["sources", "install.wim"], ["SOURCES", "BOOT.WIM"], ["bootmgr.efi"], ["sources"]] {
            guard let file = (try? volume.file(at: path)) ?? nil else { continue }
            for offset in [0, file.size / 2, file.size &- 1, file.size, UInt64.max] {
                guard let read = try? file.read(at: offset, count: 4096) else { continue }
                let left = offset < file.size ? file.size - offset : 0
                guard UInt64(read.count) <= min(4096, left) else { fatalError("udf: a read past the file") }
            }
        }
        if case .media(let media) = WindowsMediaReading.read(size: UInt64(image.count), read: image.udfRead) {
            WIMListFuzz.check(media.images)
        }
    }

    static func program(layout: Int, cut: Int? = nil, _ patches: [(Int, Int, [UInt8])]) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(layout, of: layouts.count)
        program.flag(cut != nil)
        if let cut {
            program.integer(UInt32(cut))
        }
        for (region, offset, bytes) in patches {
            program.patch(region: region, of: 9, offset: offset, bytes)
        }
        return program.bytes
    }

    // Each layout whole; NSR03 for NSR02; a type 2 partition map; a root entry's descriptors; an image cut inside its
    // partition.
    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("microsoft", program(layout: 0, [])),
            FuzzSeed("extended-long", program(layout: 1, [])),
            FuzzSeed("continued-unrecorded", program(layout: 2, [])),
            FuzzSeed("nsr03", program(layout: 0, [(2, 1, Array("NSR03".utf8))])),
            FuzzSeed("metadata-map", program(layout: 0, [(6, 440, [2, 64])])),
            FuzzSeed(
                "root-descriptors", program(layout: 0, [(8, SyntheticUDF.blockSize + 176, [0xFF, 0xFF, 0xFF, 0xFF])])),
            FuzzSeed("cut", program(layout: 0, cut: 321 * SyntheticUDF.blockSize, [])),
        ]
    }
}

// A WIM's header with its file's size, or its image list as UTF-16 with its BOM: Microsoft's, patched, or raw. What
// the parser keeps decodes as the reader child's line does.
enum WIMListFuzz {
    static let header = Array(WindowsMediaSamples.wim().prefix(WindowsImageFile.headerSize))
    static let list = [UInt8](WindowsMediaSamples.list())

    static let target = FuzzTarget(
        name: "wim-image-list", maximumSize: 4096,
        words: [0, 1, 2, 4, 8, 12, 9, 208, 26100, 26300, UInt64(WindowsImageFile.maximumListSize), UInt64(UInt32.max)],
        tokens: [
            "<IMAGE INDEX=\"", "<EDITIONID>", "<ARCH>", "<BUILD>", "<LANGUAGE>", "<!DOCTYPE", "<!ENTITY", "&#",
            "</WINDOWS>", "<INSTALLATIONTYPE>", "MSWIM",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        switch input.choice(3) {
        case 0:
            var bytes = header
            let size = input.integer(UInt64.self)
            input.patch(&bytes, regions: [0..<WindowsImageFile.headerSize])
            guard let range = try? WindowsImageFile.header(Data(bytes), fileSize: size) else { return }
            guard range.upperBound <= size, range.count <= WindowsImageFile.maximumListSize else {
                fatalError("wim-image-list: a list outside its file")
            }
        case 1:
            var bytes = list
            input.patch(&bytes, regions: [2..<list.count])
            if let images = try? WindowsImageFile.images(fromList: Data(bytes)) { check(images) }
        default:
            if let images = try? WindowsImageFile.images(fromList: Data([0xFF, 0xFE] + input.rest())) { check(images) }
        }
    }

    static func check(_ images: [WindowsImage]) {
        guard images.count <= WindowsImageFile.maximumImages else { fatalError("wim-image-list: too many images") }
        let media = WindowsMedia(imageFile: .wim, images: images)
        guard let line = try? JSONEncoder().encode(WindowsMediaReading.media(media)),
            (try? JSONDecoder().decode(WindowsMediaReading.self, from: line)) == .media(media)
        else { fatalError("wim-image-list: the parser kept what the line's decoder refuses") }
    }

    static func text(_ text: String) -> [UInt8] {
        var program = FuzzProgram()
        program.choice(2, of: 3)
        program.rest(Array([UInt8](WindowsMediaSamples.list(text)).dropFirst(2)))
        return program.bytes
    }

    // Microsoft's header and list, the list with a patched edition, an x64 evaluation, Windows Server's evaluation, a
    // DOCTYPE, and a list cut short.
    static var seeds: [FuzzSeed] {
        var headerProgram = FuzzProgram()
        headerProgram.choice(0, of: 3)
        headerProgram.integer(UInt64(WindowsMediaSamples.wim().count))
        var listProgram = FuzzProgram()
        listProgram.choice(1, of: 3)
        var patched = FuzzProgram()
        patched.choice(1, of: 3)
        patched.patch(region: 0, of: 1, offset: 600, Array("<".utf16.flatMap { [UInt8($0), 0] }))
        let evaluation = WindowsMediaSamples.ListedImage(
            index: 1, editionID: "EnterpriseEval", architecture: 9, build: 26100,
            name: "Windows 11 Enterprise Evaluation")
        let full = WindowsMediaSamples.listText(WindowsMediaSamples.images26300)
        return [
            FuzzSeed("header", headerProgram.bytes), FuzzSeed("list", listProgram.bytes),
            FuzzSeed("patched", patched.bytes),
            FuzzSeed("x64-evaluation", text(WindowsMediaSamples.listText([evaluation]))),
            FuzzSeed("server-evaluation", text(WindowsMediaSamples.listText(WindowsMediaSamples.server2025()))),
            FuzzSeed("doctype", text("<!DOCTYPE WIM [<!ENTITY e SYSTEM \"file:///etc/passwd\">]><WIM>&e;</WIM>")),
            FuzzSeed("cut", text(String(full.prefix(full.count / 2)))),
        ]
    }
}
