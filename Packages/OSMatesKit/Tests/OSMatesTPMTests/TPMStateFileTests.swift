import CryptoKit
import Foundation
import Testing

@testable import OSMatesTPM

@Suite struct TPMStateFileTests {
    let blob = Data((0..<6261).map { UInt8(truncatingIfNeeded: $0 &* 31) })

    @Test func putsTheLengthAndSHA256BeforeTheState() throws {
        let file = TPMStateFile.encode(blob)
        #expect(file.count == 48 + blob.count)
        #expect(Array(file.prefix(8)) == Array("OSMTPM".utf8) + [0, 1])
        #expect(Array(file[8..<16]) == [0x75, 0x18, 0, 0, 0, 0, 0, 0], "6261 bytes")
        #expect(file.subdata(in: 16..<48) == Data(SHA256.hash(data: blob)))
        #expect(try TPMStateFile.decode(file) == blob)
        #expect(try TPMStateFile.decode(file.subdata(in: 0..<file.count)) == blob)
    }

    @Test func refusesWhatIsNotAWholeStateFile() {
        let file = TPMStateFile.encode(blob)
        #expect(throws: TPMStateFile.Problem.short(10)) { try TPMStateFile.decode(Data(count: 10)) }
        var foreign = file
        foreign[0] = UInt8(ascii: "X")
        #expect(throws: TPMStateFile.Problem.foreign) { try TPMStateFile.decode(foreign) }
        #expect(throws: TPMStateFile.Problem.foreign) { try TPMStateFile.decode(blob) }
        var length = TPMStateFile.encode(Data(count: 90))
        length.replaceSubrange(8..<16, with: [100, 0, 0, 0, 0, 0, 0, 0])
        #expect(throws: TPMStateFile.Problem.length(named: 100, found: 90)) { try TPMStateFile.decode(length) }
        var flipped = file
        flipped[48 + 3000] ^= 0x01
        #expect(throws: TPMStateFile.Problem.digest) { try TPMStateFile.decode(flipped) }
        #expect(throws: TPMStateFile.Problem.tooLarge(2 << 20)) { try TPMStateFile.decode(Data(count: 2 << 20)) }

        let reasons = [
            TPMStateFile.Problem.short(10), .foreign, .length(named: 100, found: 90), .digest, .tooLarge(2 << 20),
        ].map(\.reason)
        #expect(Set(reasons).count == reasons.count)
        #expect(TPMStateFile.Problem.digest.reason.contains("SHA-256"))
    }
}
