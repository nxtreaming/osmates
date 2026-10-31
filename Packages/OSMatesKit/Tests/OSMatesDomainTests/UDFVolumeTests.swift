import Foundation
import OSMatesTesting
import Testing

@testable import OSMatesDomain

@Suite struct UDFVolumeTests {
    static let payload = (0..<10_000).map { UInt8(truncatingIfNeeded: $0 &* 31 &+ 7) }

    func volume(_ image: SyntheticUDF) throws(UDFError) -> UDFVolume {
        let bytes = image.bytes
        return try UDFVolume(size: UInt64(bytes.count), read: bytes.udfRead)
    }

    func file(_ layout: SyntheticUDF.Layout, bytes: [UInt8] = payload) throws -> UDFFile {
        try #require(
            try volume(SyntheticUDF.windows(installImage: bytes, layout: layout)).file(at: ["sources", "install.wim"]))
    }

    // The 26300 ISO's shape: an anchor at 256, one physical partition, file entries with short descriptors.
    @Test func findsTheImageWithoutCase() throws {
        let volume = try volume(SyntheticUDF.windows(installImage: Self.payload))
        for path in [["sources", "install.wim"], ["SOURCES", "Install.WIM"]] {
            let file = try #require(try volume.file(at: path))
            #expect(file.size == UInt64(Self.payload.count))
            #expect(try [UInt8](file.read(at: 0, count: Self.payload.count)) == Self.payload)
        }
        #expect(try volume.file(at: ["sources", "install.esd"]) == nil)
        #expect(try volume.file(at: ["sources"]) == nil, "a directory is not a file")
        #expect(try volume.file(at: ["bootmgr.efi", "x"]) == nil)
    }

    @Test func readsAcrossExtents() throws {
        let file = try file(SyntheticUDF.Layout(extentSize: 2048))
        #expect(try [UInt8](file.read(at: 2040, count: 20)) == Array(Self.payload[2040..<2060]))
        #expect(try [UInt8](file.read(at: 9990, count: 100)) == Array(Self.payload[9990...]))
        #expect(try file.read(at: 10_000, count: 1).isEmpty)
    }

    @Test func findsAnAnchorOnlyAtTheEndLess256() throws {
        var image = SyntheticUDF.windows(installImage: Self.payload)
        image.anchorAtEnd = true
        #expect(try volume(image).file(at: ["sources", "install.wim"])?.size == 10_000)
    }

    @Test func readsExtendedEntriesLongAndEmbeddedDescriptorsAndContinuations() throws {
        let extended = try file(SyntheticUDF.Layout(extended: true, descriptors: .long, extentSize: 4096))
        #expect(try [UInt8](extended.read(at: 0, count: 10_000)) == Self.payload)
        let small = Array(Self.payload.prefix(300))
        let embedded = try file(SyntheticUDF.Layout(descriptors: .embedded), bytes: small)
        #expect(try [UInt8](embedded.read(at: 10, count: 50)) == Array(small[10..<60]))
        // Three descriptors a block: the entry's two and a continuation, then the rest in the next.
        let continued = try file(SyntheticUDF.Layout(extentSize: 2048, descriptorsPerBlock: 3))
        #expect(try [UInt8](continued.read(at: 0, count: 10_000)) == Self.payload)
    }

    @Test func readsUnrecordedExtentsAsZeros() throws {
        var bytes = Self.payload
        bytes.replaceSubrange(2048..<4096, with: [UInt8](repeating: 0, count: 2048))
        let file = try file(SyntheticUDF.Layout(extentSize: 2048, unrecorded: [1]), bytes: bytes)
        #expect(try [UInt8](file.read(at: 2000, count: 200)) == Array(bytes[2000..<2200]))
    }

    @Test func decodesBothNameFormsAndSkipsDeletedEntries() throws {
        let image = SyntheticUDF(root: [
            .wide(.directory("Sources", [.file("Install.wim", [1, 2, 3])])),
            .deleted("gone.txt"),
            .file("gone.txt.2", [9]),
        ])
        let volume = try volume(image)
        #expect(try volume.file(at: ["sources", "install.wim"])?.size == 3)
        #expect(try volume.file(at: ["gone.txt"]) == nil)
        #expect(UDFVolume.name([16, 0xD8, 0x00]) == nil, "a lone surrogate")
        #expect(UDFVolume.name([8] + Array("é".unicodeScalars.map { UInt8($0.value) })) == "é")
    }

    @Test func refusesAnISO9660OnlyImage() {
        var image = SyntheticUDF.windows(installImage: Self.payload)
        image.recognizes = false
        #expect(throws: UDFError.notUDF) { try volume(image) }
        #expect(throws: UDFError.notUDF) {
            try UDFVolume(size: 1 << 20, read: [UInt8](repeating: 0x42, count: 1 << 20).udfRead)
        }
    }

    @Test func refusesWhatItCannotRead() throws {
        var metadata = SyntheticUDF.windows(installImage: Self.payload)
        metadata.mapType = 2
        #expect(throws: UDFError.unreadable(.partitionMap)) { try volume(metadata) }

        var blocks = SyntheticUDF.windows(installImage: Self.payload)
        blocks.blockSizeInVolume = 512
        #expect(throws: UDFError.unreadable(.logicalVolume)) { try volume(blocks) }

        var directory = SyntheticUDF(root: [.file("a", [1])])
        directory.rootLength = 5 << 20
        #expect(throws: UDFError.unreadable(.directoryTooLarge)) {
            try volume(directory).file(at: ["a"])
        }
        #expect(throws: UDFError.unreadable(.tooManyExtents)) {
            try file(SyntheticUDF.Layout(extentSize: 1), bytes: [UInt8](repeating: 1, count: 4097))
        }
        #expect(throws: UDFError.unreadable(.tooManyContinuations)) {
            try file(
                SyntheticUDF.Layout(extentSize: 1, descriptorsPerBlock: 2), bytes: [UInt8](repeating: 1, count: 20))
        }
        // A length no extent reaches, up to the largest a file entry holds.
        #expect(throws: UDFError.unreadable(.fileEntry)) { try file(SyntheticUDF.Layout(length: .max)) }
    }

    @Test func refusesABadChecksumLocationOrTruncatedImage() throws {
        let good = SyntheticUDF.windows(installImage: Self.payload).bytes
        var checksum = good
        checksum[320 * 2048 + 4] &+= 1
        #expect(throws: UDFError.unreadable(.checksum)) {
            try UDFVolume(size: UInt64(checksum.count), read: checksum.udfRead)
        }
        var location = good
        location[320 * 2048 + 12] = 9
        location[320 * 2048 + 4] &+= 9
        #expect(throws: UDFError.unreadable(.location)) {
            try UDFVolume(size: UInt64(location.count), read: location.udfRead)
        }
        let truncated = Array(good.prefix(321 * 2048))
        #expect(throws: UDFError.self) {
            try UDFVolume(size: UInt64(truncated.count), read: truncated.udfRead).file(at: ["sources", "install.wim"])
        }
    }

    // A read that comes back short, as a file cut while it is read, is refused.
    @Test func refusesAShortRead() throws {
        let bytes = SyntheticUDF.windows(installImage: Self.payload).bytes
        let short: UDFVolume.Read = { offset, count in
            guard offset < UInt64(bytes.count) else { return Data() }
            return Data(bytes[Int(offset)..<min(bytes.count, Int(offset) + max(count / 2, 1))])
        }
        #expect(throws: UDFError.self) { try UDFVolume(size: UInt64(bytes.count), read: short) }
    }
}
