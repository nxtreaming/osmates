import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesImages

// The expanding images and DiskDescriptor.xml come from ImportFixtures' writers, which QEMU's reader of the format
// reads back the same in the host cross-check (ADR-0117).
@Suite(.timeLimit(.minutes(1))) struct ExpandingImageTests {
    static let disk = ImportFixtures.patterned()
    static let sectors = disk.count / 512

    // The test's own folder, whose handles an image reads through until the test ends.
    let scratch: ImportTestFolder

    init() throws {
        scratch = try ImportTestFolder()
    }

    func image(_ options: ImportFixtures.ExpandingOptions = ImportFixtures.ExpandingOptions()) throws -> ExpandingImage
    {
        let name = "disk-\(UUID().uuidString).hds"
        try scratch.write(name, ImportFixtures.expandingImage(Self.disk, options))
        return try ExpandingImage(#require(try scratch.named().input(name)), name: name)
    }

    func contents(_ image: ExpandingImage) throws -> Data {
        try ExpandingDisk(single: image).contents()
    }

    @Test func readsBothMagicsAndTheirTableUnits() throws {
        for extended in [false, true] {
            var options = ImportFixtures.ExpandingOptions()
            options.extendedMagic = extended
            #expect(try contents(image(options)) == Self.disk)
        }
    }

    @Test func dataOffsetZeroOnTheFirstMagicFollowsTheTable() throws {
        var options = ImportFixtures.ExpandingOptions()
        options.extendedMagic = false
        options.dataOffsetZero = true
        #expect(try contents(image(options)) == Self.disk)
    }

    @Test func theEmptyFlagReadsNothing() throws {
        var options = ImportFixtures.ExpandingOptions()
        options.emptyFlag = true
        #expect(try contents(image(options)) == Data(count: Self.disk.count))
    }

    @Test func readsClosedAndOlderImagesAndRefusesAnOpenOne() throws {
        for inUse: UInt32 in [0, ExpandingImage.closed] {
            var options = ImportFixtures.ExpandingOptions()
            options.inUse = inUse
            #expect(try !image(options).isOpen)
        }
        var open = ImportFixtures.ExpandingOptions()
        open.inUse = ExpandingImage.open
        let folder = try ImportTestFolder()
        try folder.write("disk.hds", ImportFixtures.expandingImage(Self.disk, open))
        #expect(try folder.refusal(chosen: "disk.hds") == .stillOpen(file: "disk.hds"))
    }

    @Test func aTableWithMoreEntriesIsReadAndOneWithFewerRefused() throws {
        var more = ImportFixtures.ExpandingOptions()
        more.extraEntries = 7
        #expect(try contents(image(more)) == Self.disk)
        var bytes = ImportFixtures.expandingImage(Self.disk)
        ImportFixtures.put(&bytes, UInt32(1), at: 32)
        let folder = try ImportTestFolder()
        try folder.write("disk.hds", bytes)
        #expect(throws: ImportProblem.malformed(.bat)) {
            try ExpandingImage(#require(try folder.named().input("disk.hds")), name: "disk.hds")
        }
    }

    @Test func refusesEntriesOutsideTheData() throws {
        var options = ImportFixtures.ExpandingOptions()
        options.extendedMagic = false
        // A table longer than a sector, so that the data starts at sector 2.
        options.extraEntries = 200
        let original = ImportFixtures.expandingImage(Self.disk, options)
        // Sector 1, inside the table, and a sector past the file.
        for entry: UInt32 in [1, 0x7FFF_FFFF] {
            var bytes = original
            ImportFixtures.put(&bytes, entry, at: 64)
            let folder = try ImportTestFolder()
            try folder.write("disk.hds", bytes)
            #expect(throws: ImportProblem.malformed(.bat)) {
                try ExpandingImage(#require(try folder.named().input("disk.hds")), name: "disk.hds")
            }
        }
        var large = original
        ImportFixtures.put(&large, UInt32(9_000_000), at: 32)
        let folder = try ImportTestFolder()
        try folder.write("disk.hds", large)
        #expect(throws: ImportProblem.malformed(.bat)) {
            try ExpandingImage(#require(try folder.named().input("disk.hds")), name: "disk.hds")
        }
    }

    // A chain under a DiskDescriptor.xml: a top over a base, with the top named or the predefined one.
    func hdd(top: String?, images: [ImportFixtures.XMLImage], files: [String: Data]) throws -> ImportTestFolder {
        let folder = try ImportTestFolder()
        try folder.write(
            "Windows.hdd/DiskDescriptor.xml",
            ImportFixtures.diskDescriptor(sectors: Self.sectors, images: images, top: top))
        for (name, data) in files {
            try folder.write("Windows.hdd/\(name)", data)
        }
        return folder
    }

    @Test func readsChainsByTheirTopGUIDAndByThePredefinedTop() throws {
        let baseGUID = "{11111111-2222-3333-4444-555555555555}"
        var topOptions = ImportFixtures.ExpandingOptions()
        topOptions.clusters = [4]
        var changed = Self.disk
        changed.replaceSubrange(4 * 65536..<5 * 65536, with: Data(repeating: 0x77, count: 65536))
        let files = [
            "base.hds": ImportFixtures.expandingImage(Self.disk),
            "top.hds": ImportFixtures.expandingImage(changed, topOptions),
        ]
        for top in [nil, ImportFixtures.topGUID] {
            let folder = try hdd(
                top: top,
                images: [
                    ImportFixtures.XMLImage(guid: baseGUID, file: "base.hds"),
                    ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "top.hds", parent: baseGUID),
                ], files: files)
            let (source, format) = try MachineImportSurveyor.open("Windows.hdd/DiskDescriptor.xml", folder.named())
            let disk = try #require(source.reader)
            #expect(format == .hddExpanding)
            #expect(try disk.contents() == changed)
            #expect((disk as? ExpandingDisk)?.snapshotsBelow == 1)
        }
    }

    @Test func aPlainRootReadsUnderAnExpandingTop() throws {
        let baseGUID = "{11111111-2222-3333-4444-555555555555}"
        var topOptions = ImportFixtures.ExpandingOptions()
        topOptions.clusters = []
        let folder = try hdd(
            top: nil,
            images: [
                ImportFixtures.XMLImage(guid: baseGUID, type: "Plain", file: "base.hds"),
                ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "top.hds", parent: baseGUID),
            ],
            files: ["base.hds": Self.disk, "top.hds": ImportFixtures.expandingImage(Self.disk, topOptions)])
        let disk = try #require(
            try MachineImportSurveyor.open("Windows.hdd/DiskDescriptor.xml", folder.named()).0.reader)
        #expect(try disk.contents() == Self.disk)
    }

    @Test func refusesWhatItDoesNotRead() throws {
        let one = [ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "disk.hds")]
        let file = ["Windows.hdd/disk.hds": ImportFixtures.expandingImage(Self.disk)]
        func refusal(_ xml: Data) throws -> ImportProblem? {
            let folder = try ImportTestFolder()
            try folder.write("Windows.hdd/DiskDescriptor.xml", xml)
            for (name, data) in file { try folder.write(name, data) }
            do {
                _ = try MachineImportSurveyor.open("Windows.hdd/DiskDescriptor.xml", folder.named())
                return nil
            } catch let problem as ImportProblem {
                return problem
            }
        }
        #expect(
            try refusal(
                ImportFixtures.diskDescriptor(sectors: Self.sectors, images: one, top: ImportFixtures.backupGUID))
                == .malformed(.diskDescriptor))
        #expect(
            try refusal(ImportFixtures.diskDescriptor(sectors: Self.sectors, images: one, storages: 2))
                == .unsupported(.splitStorage))
        #expect(
            try refusal(ImportFixtures.diskDescriptor(sectors: Self.sectors, images: one, padding: 1))
                == .unsupported(.paddedImage))
        #expect(
            try refusal(
                ImportFixtures.diskDescriptor(
                    sectors: Self.sectors,
                    images: [ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "gone.hds")]))
                == .missingFile("Windows.hdd/gone.hds"))
        let a = "{AAAAAAAA-0000-0000-0000-000000000001}"
        let cycle = [
            ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "disk.hds", parent: a),
            ImportFixtures.XMLImage(guid: a, file: "disk.hds", parent: ImportFixtures.topGUID),
        ]
        #expect(try refusal(ImportFixtures.diskDescriptor(sectors: Self.sectors, images: cycle)) == .malformed(.chain))
        #expect(
            try refusal(
                ImportFixtures.diskDescriptor(
                    sectors: Self.sectors, images: one, encryption: "{AAAAAAAA-0000-0000-0000-000000000001}"))
                == .encrypted)
        #expect(
            try refusal(ImportFixtures.diskDescriptor(sectors: Self.sectors, images: one, doctype: true))
                == .malformed(.diskDescriptor))
    }

    @Test func refusesADocumentTypeInAnyEncoding() throws {
        let one = [ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "disk.hds")]
        let text = String(
            decoding: ImportFixtures.diskDescriptor(sectors: Self.sectors, images: one, doctype: true), as: UTF8.self)
        let plain = ImportFixtures.diskDescriptor(sectors: Self.sectors, images: one)
        let latin = String(decoding: plain, as: UTF8.self).replacingOccurrences(of: "UTF-8", with: "ISO-8859-1")
        let refused = [
            try #require(text.data(using: .utf16)),
            try #require(text.data(using: .utf16LittleEndian)),
            try #require(text.data(using: .utf16BigEndian)),
            try #require(text.data(using: .utf32)),
            Data(latin.utf8),
        ]
        for data in refused {
            #expect(throws: ImportProblem.malformed(.diskDescriptor)) { try DiskDescriptorXML(data) }
        }
        #expect(DiskDescriptorXML.isUTF8(Data([0xEF, 0xBB, 0xBF]) + plain))
        #expect(try DiskDescriptorXML(Data([0xEF, 0xBB, 0xBF]) + plain).chain.map(\.file) == ["disk.hds"])
    }

    @Test func readsARootOfAnyName() throws {
        let one = [ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "disk.hds")]
        for root in ["DiskImage", "Image", "x"] {
            let descriptor = try DiskDescriptorXML(
                ImportFixtures.diskDescriptor(sectors: Self.sectors, images: one, root: root))
            #expect(descriptor.chain.map(\.file) == ["disk.hds"] && descriptor.blockSize == 128)
        }
    }

    @Test func takesNoSignInANumber() throws {
        let one = [ImportFixtures.XMLImage(guid: ImportFixtures.topGUID, file: "disk.hds")]
        let plain = String(decoding: ImportFixtures.diskDescriptor(sectors: Self.sectors, images: one), as: UTF8.self)
        #expect(try DiskDescriptorXML(Data(plain.utf8)).blockSize == 128)
        let signed: [(String, String, ImportProblem)] = [
            ("<Disk_size>\(Self.sectors)<", "<Disk_size>+\(Self.sectors)<", .malformed(.diskDescriptor)),
            ("<Padding>0<", "<Padding>-0<", .unsupported(.paddedImage)),
            ("<Start>0<", "<Start>-0<", .malformed(.diskDescriptor)),
            ("<End>\(Self.sectors)<", "<End>+\(Self.sectors)<", .malformed(.diskDescriptor)),
            ("<Blocksize>128<", "<Blocksize>+128<", .malformed(.diskDescriptor)),
        ]
        for (number, sign, problem) in signed {
            let xml = plain.replacingOccurrences(of: number, with: sign)
            #expect(xml != plain)
            #expect(throws: problem, "\(sign)") { try DiskDescriptorXML(Data(xml.utf8)) }
        }
    }
}
