import Foundation
import Testing

@testable import OSMatesSecurityKey

func hex(_ text: String) -> Data {
    let digits = Array(text.filter(\.isHexDigit))
    return Data(stride(from: 0, to: digits.count, by: 2).map { UInt8(String(digits[$0...$0 + 1]), radix: 16)! })
}

@Suite(.timeLimit(.minutes(1))) struct CBORTests {
    // RFC 8949, Appendix A, the examples CTAP's subset has: each encodes to the bytes and decodes back.
    static let examples: [(CBOR, String)] = [
        (0, "00"), (1, "01"), (10, "0a"), (23, "17"), (24, "1818"), (25, "1819"), (100, "1864"), (1000, "1903e8"),
        (1_000_000, "1a000f4240"), (.unsigned(1_000_000_000_000), "1b000000e8d4a51000"),
        (.unsigned(18_446_744_073_709_551_615), "1bffffffffffffffff"), (-1, "20"), (-10, "29"), (-100, "3863"),
        (-1000, "3903e7"), (.negative(18_446_744_073_709_551_615), "3bffffffffffffffff"), (false, "f4"),
        (true, "f5"), (.null, "f6"), (.bytes(Data()), "40"), (.bytes(Data([1, 2, 3, 4])), "4401020304"),
        ("", "60"), ("a", "6161"), ("IETF", "6449455446"), ("\"\\", "62225c"), ("\u{00fc}", "62c3bc"),
        ("\u{6c34}", "63e6b0b4"), ("\u{10151}", "64f0908591"), (.array([]), "80"), (.array([1, 2, 3]), "83010203"),
        (.array([1, .array([2, 3]), .array([4, 5])]), "8301820203820405"),
        (.array((1...25).map { CBOR($0) }), "98190102030405060708090a0b0c0d0e0f101112131415161718181819"),
        (CBOR.map([:]), "a0"), (CBOR.map([(1, 2), (3, 4)]), "a201020304"),
        (.array(["a", CBOR.map([("b", "c")])]), "826161a161626163"),
        (
            CBOR.map([("a", "A"), ("b", "B"), ("c", "C"), ("d", "D"), ("e", "E")]),
            "a56161614161626142616361436164614461656145"
        ),
    ]

    @Test(arguments: examples.indices) func encodesAndDecodesTheRFCsExamples(_ index: Int) throws {
        let (value, bytes) = Self.examples[index]
        #expect(CBOREncoder.encode(value) == hex(bytes))
        #expect(try CBORDecoder.decode(hex(bytes)) == value)
    }

    // RFC 8949, Appendix A's floats, which a key keeps at their width and never writes otherwise.
    @Test func keepsAFloatAtItsWidth() throws {
        for bytes in ["f93c00", "fa47c35000", "fb3ff199999999999a"] {
            #expect(CBOREncoder.encode(try CBORDecoder.decode(hex(bytes))) == hex(bytes))
        }
    }

    // CTAP 2.1, 8: a map's keys sort by their encodings, the shorter first, whatever order they were given in.
    @Test func sortsMapKeysCanonically() {
        let map: CBOR = CBOR.map([("type", "public-key"), ("alg", -7), (3, 0), (-1, 1), ("b", 1), ("aa", 1)])
        let keys = map.map!.entries.map(\.key)
        #expect(keys == [3, -1, "b", "aa", "alg", "type"])
    }

    // CTAP 2.1, 11.3.6's authenticatorMakeCredential, as the NFC example sends it, after its command byte.
    static let makeCredential = hex(
        """
        A8015820687134968222EC17202E42505F8ED2B16AE22F16BB05B88C25DB9E
        602645F14102A262696469746573742E63746170646E616D6569746573742E63
        74617003A362696458202B6689BB18F4169F069FBCDF50CB6EA3C60A861B9A7B
        63946983E0B577B78C70646E616D6571746573746374617040637461702E636F
        6D6B646973706C61794E616D65695465737420437461700483A263616C672664
        747970656A7075626C69632D6B6579A263616C6739010064747970656A707562
        6C69632D6B6579A263616C67382464747970656A7075626C69632D6B657906A1
        6B686D61632D736563726574F507A162726BF50850FC43AAA411D948CC6C3706
        8B8DA1D5080901
        """)

    @Test func decodesTheSpecsMakeCredentialRequest() throws {
        let decoded = try CBORDecoder.decode(Self.makeCredential)
        let map = try #require(decoded.map)
        #expect(map[1]?.bytes == hex("687134968222EC17202E42505F8ED2B16AE22F16BB05B88C25DB9E602645F141"))
        #expect(map[2]?.map?["id"] == "test.ctap")
        #expect(map[3]?.map?["name"] == "testctap@ctap.com")
        #expect(map[3]?.map?["displayName"] == "Test Ctap")
        #expect(map[4]?.array?.compactMap { $0.map?["alg"]?.integer } == [-7, -257, -37])
        #expect(map[6]?.map?["hmac-secret"] == true)
        #expect(map[7]?.map?["rk"] == true)
        #expect(map[8]?.bytes?.count == 16)
        #expect(map[9] == 1)
        // Canonical as it came, so it encodes back to its bytes.
        #expect(CBOREncoder.encode(decoded) == Self.makeCredential)
        #expect(try CTAPRequest.choosesES256(map[4]))
        #expect(try CTAPRequest.party(map[2]).id == "test.ctap")
    }

    // CTAP 2.1, 10.2's COSE_Key of a P-256 key, with ES256.
    @Test func decodesTheSpecsCOSEKey() throws {
        let bytes = hex(
            """
            A5010203262001215820E87625896EE4E46DC032766E8087962F36DF9DFE8B56
            7F3763015B1990A60E1422582027DE612D66418BDA1950581EBC5C8C1DAD710C
            B14C22F8C97045F4612FB20C91
            """)
        let key = try #require(try CBORDecoder.decode(bytes).map)
        #expect(key[1] == 2 && key[3] == -7 && key[-1] == 1)
        let x963 = Data([4]) + key[-2]!.bytes! + key[-3]!.bytes!
        #expect(CBOREncoder.encode(COSE.ec2(x963, algorithm: COSE.es256)) == bytes)
    }

    // What the canonical form rules out, and what CTAP does not use (8).
    static let refused: [(String, CBORDecodingError)] = [
        ("1817", .invalid), ("190017", .invalid), ("1a000000ff", .invalid), ("1b00000000ffffffff", .invalid),
        ("3817", .invalid), ("5801ff", .invalid), ("9f01ff", .unsupported), ("5f4101ff", .unsupported),
        ("c11a514b67b0", .unsupported), ("a2616201616101", .invalid), ("a2616101616101", .invalid),
        ("a1820102", .unsupported), ("0000", .invalid), ("62c3", .invalid), ("62c328", .invalid),
        ("f7", .unsupported), ("f820", .unsupported), ("1c", .invalid), ("", .invalid), ("9a00010000", .invalid),
        ("85", .invalid), ("a301", .invalid),
    ]

    @Test(arguments: refused.indices) func refusesWhatIsNotCanonicalCTAP(_ index: Int) {
        let (bytes, error) = Self.refused[index]
        #expect(throws: error) { try CBORDecoder.decode(hex(bytes)) }
    }

    // At most four maps and arrays inside one another.
    @Test func takesFourLevelsAndNoMore() throws {
        #expect(try CBORDecoder.decode(hex("81818181" + "00")) == .array([.array([.array([.array([0])])])]))
        #expect(throws: CBORDecodingError.invalid) { try CBORDecoder.decode(hex("8181818181" + "00")) }
        #expect(try CBORDecoder.decode(hex("a101a102a103a10400")).map != nil)
        #expect(throws: CBORDecodingError.invalid) { try CBORDecoder.decode(hex("a101a102a103a104a10500")) }
    }
}
