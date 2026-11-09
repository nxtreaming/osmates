import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesCredentialProxy

@Suite struct ValueScannerTests {
    typealias Pattern = CredentialSubstitution.ResponsePattern

    static let value = Array("s3cr3t/v@lue".utf8)
    static let placeholder = Array("osm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".utf8)

    static var patterns: [Pattern] {
        [
            Pattern(match: value, replacement: placeholder),
            Pattern(match: CredentialSubstitution.percentEncoded(value, uppercase: true), replacement: placeholder),
            Pattern(match: CredentialSubstitution.percentEncoded(value, uppercase: false), replacement: placeholder),
        ]
    }

    func scanned(_ input: [UInt8], pieces size: Int, patterns: [Pattern] = Self.patterns) -> ([UInt8], Int) {
        var scanner = ValueScanner(patterns)
        var output: [UInt8] = []
        var offset = 0
        while offset < input.count {
            output += scanner.feed(input[offset..<min(offset + size, input.count)])
            offset += size
        }
        output += scanner.finish()
        return (output, scanner.replacements)
    }

    @Test func findsAValueSplitAtEveryByte() {
        let input = Array("{\"token\":\"".utf8) + Self.value + Array("\",\"again\":\"".utf8) + Self.value + [0x22]
        let expected =
            Array("{\"token\":\"".utf8) + Self.placeholder + Array("\",\"again\":\"".utf8) + Self.placeholder + [0x22]
        for size in 1...input.count {
            let (output, count) = scanned(input, pieces: size)
            #expect(output == expected, "\(size)")
            #expect(count == 2, "\(size)")
        }
    }

    @Test func turnsBackPercentEncodedFormsInEitherCase() {
        let upper = CredentialSubstitution.percentEncoded(Self.value, uppercase: true)
        let lower = CredentialSubstitution.percentEncoded(Self.value, uppercase: false)
        #expect(upper != lower)
        let input = Array("Location: /cb?t=".utf8) + upper + Array("&u=".utf8) + lower
        let (output, count) = scanned(input, pieces: 3)
        #expect(output == Array("Location: /cb?t=".utf8) + Self.placeholder + Array("&u=".utf8) + Self.placeholder)
        #expect(count == 2)
    }

    @Test func prefersTheLongestMatchAtAPlace() {
        let patterns = [
            Pattern(match: Array("abc".utf8), replacement: Array("1".utf8)),
            Pattern(match: Array("abcdef".utf8), replacement: Array("2".utf8)),
        ]
        for size in 1...9 {
            #expect(scanned(Array("xabcdefabcx".utf8), pieces: size, patterns: patterns).0 == Array("x21x".utf8))
        }
    }

    @Test func replacementsMayBeLongerOrShorter() {
        let patterns = [
            Pattern(match: Array("long-secret-value".utf8), replacement: Array("p".utf8)),
            Pattern(match: Array("x9".utf8), replacement: Array("a-much-longer-placeholder".utf8)),
        ]
        let (output, count) = scanned(Array("[long-secret-value][x9]".utf8), pieces: 4, patterns: patterns)
        #expect(output == Array("[p][a-much-longer-placeholder]".utf8))
        #expect(count == 2)
    }

    @Test func holdsBackOnlyWhatCouldBeginAMatch() {
        var scanner = ValueScanner(Self.patterns)
        #expect(scanner.feed(Array("plain text with no s".utf8)) == Array("plain text with no ".utf8))
        #expect(scanner.feed(Array("ecret".utf8)) == Array("secret".utf8))
        #expect(scanner.feed(Array("xyz".utf8)) == Array("xyz".utf8))
        #expect(scanner.finish().isEmpty)
    }

    @Test func aPrefixAtTheEndGoesOutAsItCame() {
        let (output, count) = scanned(Array("ends with s3cr3t/v@".utf8), pieces: 5)
        #expect(output == Array("ends with s3cr3t/v@".utf8))
        #expect(count == 0)
    }

    @Test func passesALargeRandomBodyByteForByte() {
        var generator = SystemRandomNumberGenerator()
        let body = (0..<(4 * 1024 * 1024)).map { _ in UInt8.random(in: 0...255, using: &generator) }
        var scanner = ValueScanner(Self.patterns)
        var output: [UInt8] = []
        output.reserveCapacity(body.count)
        var offset = 0
        while offset < body.count {
            output += scanner.feed(body[offset..<min(offset + 65536, body.count)])
            offset += 65536
        }
        output += scanner.finish()
        #expect(scanner.replacements == 0)
        #expect(output == body)
    }

    @Test func withoutPatternsEverythingPasses() {
        var scanner = ValueScanner([])
        #expect(scanner.feed(Array("abc".utf8)) == Array("abc".utf8))
        #expect(scanner.finish().isEmpty)
    }

    @Test func findsPlaceholdersByCredential() {
        let one = CredentialID()
        let two = CredentialID()
        var finder = PlaceholderFinder([
            CredentialPlanEntry(credential: one, placeholder: "osm_1111", uses: [], value: nil),
            CredentialPlanEntry(credential: two, placeholder: "osm_2222", uses: [], value: nil),
        ])
        finder.feed(Array("body osm_22".utf8))
        finder.feed(Array("22 and osm_1".utf8))
        #expect(finder.finish() == [two])
    }
}
