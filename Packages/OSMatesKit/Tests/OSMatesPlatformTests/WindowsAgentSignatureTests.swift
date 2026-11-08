import Foundation
import Testing

// scripts/build/check-authenticode.sh on PE32+ images made here and on a file osslsigncode signed (ADR-0089).
@Suite(.timeLimit(.minutes(1))) struct WindowsAgentSignatureTests {
    static let script = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appending(path: "scripts/build/check-authenticode.sh")

    static let optional = 0x58
    static let checksum = optional + 64
    static let sizeOfImage = optional + 56
    static let directory = optional + 144

    struct Outcome {
        var status: Int32
        var error: String
    }

    static func put<Value: FixedWidthInteger>(_ value: Value, at offset: Int, in data: inout Data) {
        withUnsafeBytes(of: value.littleEndian) { data.replaceSubrange(offset..<offset + $0.count, with: $0) }
    }

    // A DOS header that points at a PE header for Arm64, an optional header with 16 data directories, then the body.
    static func image(body: Int = 1021, magic: UInt16 = 0x20B, directories: UInt32 = 16) -> Data {
        var data = Data(count: optional + 240)
        data.replaceSubrange(0..<2, with: [0x4D, 0x5A])
        put(UInt32(0x40), at: 0x3C, in: &data)
        data.replaceSubrange(0x40..<0x44, with: [0x50, 0x45, 0, 0])
        put(UInt16(0xAA64), at: 0x44, in: &data)
        put(UInt16(240), at: 0x54, in: &data)
        put(magic, at: optional, in: &data)
        put(UInt32(0x2000), at: sizeOfImage, in: &data)
        put(directories, at: optional + 108, in: &data)
        data.append(contentsOf: (0..<body).map { UInt8(truncatingIfNeeded: $0 * 31 + 7) })
        return data
    }

    static func certificate(revision: UInt16 = 0x0200, type: UInt16 = 2, payload: Int = 40) -> Data {
        var entry = Data(count: 8)
        put(UInt32(8 + payload), at: 0, in: &entry)
        put(revision, at: 4, in: &entry)
        put(type, at: 6, in: &entry)
        entry.append(contentsOf: (0..<payload).map { UInt8(truncatingIfNeeded: $0 + 1) })
        return entry
    }

    // As a signer does: a new checksum, padding to 8 bytes, the table, and the entry that points at it.
    static func sign(_ image: Data, table: Data = certificate(), padding: UInt8 = 0, extraPadding: Int = 0) -> Data {
        var signed = image
        put(UInt32(0x0001_2345), at: checksum, in: &signed)
        signed.append(Data(repeating: padding, count: (8 - signed.count % 8) % 8 + extraPadding))
        put(UInt32(signed.count), at: directory, in: &signed)
        put(UInt32(table.count), at: directory + 4, in: &signed)
        signed.append(table)
        return signed
    }

    static func check(_ unsigned: Data, _ signed: Data) throws -> Outcome {
        let folder = FileManager.default.temporaryDirectory.appending(path: "osmates-authenticode-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let (first, second) = (folder.appending(path: "agent.exe"), folder.appending(path: "agent-signed.exe"))
        try unsigned.write(to: first)
        try signed.write(to: second)
        return try check(first, second)
    }

    static func check(_ unsigned: URL, _ signed: URL) throws -> Outcome {
        let process = Process()
        process.executableURL = URL(filePath: "/bin/bash")
        process.arguments = [script.path, unsigned.path, signed.path]
        let error = Pipe()
        process.standardError = error
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        let data = error.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return Outcome(status: process.terminationStatus, error: String(decoding: data, as: UTF8.self))
    }

    static func fixture(_ name: String) throws -> URL {
        try #require(Bundle.module.url(forResource: "Fixtures/authenticode/\(name)", withExtension: "exe"))
    }

    func accepts(_ unsigned: Data, _ signed: Data, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let outcome = try Self.check(unsigned, signed)
        #expect(outcome.status == 0, "\(outcome.error)", sourceLocation: sourceLocation)
    }

    func refuses(
        _ unsigned: Data, _ signed: Data, because rule: String, sourceLocation: SourceLocation = #_sourceLocation
    ) throws {
        let outcome = try Self.check(unsigned, signed)
        #expect(outcome.status == 1 && outcome.error.contains(rule), "\(outcome.error)", sourceLocation: sourceLocation)
    }

    @Test func acceptsTheBuildWithASignature() throws {
        let image = Self.image()
        #expect(image.count % 8 != 0)
        try accepts(image, Self.sign(image))
    }

    @Test func acceptsAnAlignedBuildWithoutPadding() throws {
        let image = Self.image(body: 1016)
        #expect(image.count % 8 == 0)
        try accepts(image, Self.sign(image))
    }

    @Test func acceptsACertificateWhoseLengthLeavesOutItsPadding() throws {
        let image = Self.image()
        try accepts(image, Self.sign(image, table: Self.certificate(payload: 36) + Data(count: 4)))
    }

    @Test func refusesAChangedByteInTheBody() throws {
        let image = Self.image()
        var signed = Self.sign(image)
        signed[400] ^= 1
        try refuses(image, signed, because: "byte 400 differs")
    }

    @Test func refusesAChangedHeaderField() throws {
        let image = Self.image()
        var signed = Self.sign(image)
        Self.put(UInt32(0x3000), at: Self.sizeOfImage, in: &signed)
        try refuses(image, signed, because: "byte \(Self.sizeOfImage + 1) differs")
    }

    @Test(arguments: [checksum - 1, checksum + 4, directory - 1, directory + 8])
    func refusesAChangedByteBesideWhatTheSignerSets(byte: Int) throws {
        let image = Self.image()
        var signed = Self.sign(image)
        signed[byte] ^= 1
        try refuses(image, signed, because: "byte \(byte) differs")
    }

    @Test func refusesPaddingThatIsNotZero() throws {
        let image = Self.image()
        try refuses(image, Self.sign(image, padding: 0xFF), because: "the padding is not zero")
        try refuses(
            image, Self.sign(image, table: Self.certificate(payload: 36) + Data(repeating: 0xAB, count: 4)),
            because: "the padding is not zero")
    }

    @Test func refusesEightBytesOfPadding() throws {
        let image = Self.image()
        try refuses(image, Self.sign(image, extraPadding: 8), because: "the table does not follow the image")
    }

    @Test func refusesBytesAfterTheTable() throws {
        let image = Self.image()
        try refuses(image, Self.sign(image) + Data(repeating: 1, count: 8), because: "the table does not end the file")
    }

    @Test func refusesAnotherRevision() throws {
        let image = Self.image()
        try refuses(
            image, Self.sign(image, table: Self.certificate(revision: 0x0100)), because: "not WIN_CERT_REVISION_2_0")
    }

    @Test func refusesAnotherCertificateType() throws {
        let image = Self.image()
        try refuses(
            image, Self.sign(image, table: Self.certificate(type: 1)), because: "not WIN_CERT_TYPE_PKCS_SIGNED_DATA")
    }

    @Test func refusesTwoCertificates() throws {
        let image = Self.image()
        try refuses(
            image, Self.sign(image, table: Self.certificate() + Self.certificate()),
            because: "the table is not one certificate")
    }

    @Test func refusesAFileWithoutATable() throws {
        let image = Self.image()
        try refuses(image, image, because: "it has no certificate table")
    }

    @Test func refusesAnInputThatIsSigned() throws {
        let signed = Self.sign(Self.image())
        try refuses(signed, signed, because: "the unsigned file already has a certificate table")
    }

    @Test func refusesPE32() throws {
        let image = Self.image(magic: 0x10B)
        try refuses(image, Self.sign(image), because: "not a PE32+ image")
    }

    @Test func refusesAnImageWithoutACertificateTableEntry() throws {
        let image = Self.image(directories: 4)
        try refuses(image, Self.sign(image), because: "no certificate table entry")
    }

    @Test func refusesASignedFileShorterThanTheImage() throws {
        let image = Self.image()
        try refuses(image, Self.sign(image).prefix(image.count - 1), because: "it is shorter than the image")
    }

    @Test func refusesAnImageWithoutAPESignature() throws {
        var image = Self.image()
        image[0x41] = 0x46
        try refuses(image, Self.sign(image), because: "no PE header")
    }

    @Test func refusesAShortFile() throws {
        try refuses(
            Data(repeating: 0x4D, count: 10), Self.sign(Self.image()), because: "the unsigned file is too short")
    }

    @Test func acceptsARealSignature() throws {
        let outcome = try Self.check(Self.fixture("tiny"), Self.fixture("tiny-signed"))
        #expect(outcome.status == 0, "\(outcome.error)")
    }

    @Test func refusesARealSignatureWithAChangedByte() throws {
        var signed = try Data(contentsOf: Self.fixture("tiny-signed"))
        signed[1100] ^= 1
        try refuses(try Data(contentsOf: Self.fixture("tiny")), signed, because: "byte 1100 differs")
    }
}
