import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesCredentialProxy

@Suite struct WebSocketScannerTests {
    static let patterns = [
        CredentialSubstitution.ResponsePattern(
            match: Array("s3cr3t-value".utf8), replacement: Array("osm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".utf8))
    ]

    struct Frame: Equatable {
        var fin: Bool
        var opcode: UInt8
        var payload: [UInt8]
    }

    // Unmasked frames as a client reads them.
    static func frames(_ bytes: [UInt8]) -> [Frame] {
        var frames: [Frame] = []
        var index = 0
        while index + 2 <= bytes.count {
            var length = Int(bytes[index + 1] & 0x7F)
            var header = 2
            if length == 126 {
                length = Int(bytes[index + 2]) << 8 | Int(bytes[index + 3])
                header = 4
            } else if length == 127 {
                length = bytes[(index + 2)..<(index + 10)].reduce(0) { $0 << 8 | Int($1) }
                header = 10
            }
            frames.append(
                Frame(
                    fin: bytes[index] & 0x80 != 0, opcode: bytes[index] & 0x0F,
                    payload: Array(bytes[(index + header)..<(index + header + length)])))
            index += header + length
        }
        return frames
    }

    // A message's payload put together from its frames.
    static func messages(_ frames: [Frame]) -> [(opcode: UInt8, payload: [UInt8])] {
        var messages: [(UInt8, [UInt8])] = []
        var current: (UInt8, [UInt8])?
        for frame in frames {
            if frame.opcode >= 8 {
                messages.append((frame.opcode, frame.payload))
                continue
            }
            if frame.opcode != 0 { current = (frame.opcode, []) }
            current?.1 += frame.payload
            if frame.fin, let done = current {
                messages.append(done)
                current = nil
            }
        }
        return messages
    }

    func feedInPieces(_ bytes: [UInt8], size: Int) throws -> ([UInt8], Int) {
        var scanner = WebSocketScanner(patterns: Self.patterns)
        var output: [UInt8] = []
        var offset = 0
        while offset < bytes.count {
            output += try scanner.feed(Array(bytes[offset..<min(offset + size, bytes.count)]))
            offset += size
        }
        return (output, scanner.replacements)
    }

    @Test func scansAMessageAcrossItsContinuationFrames() throws {
        let input =
            WebSocketScanner.frame(fin: false, opcode: 1, payload: Array("{\"t\":\"s3cr".utf8))
            + WebSocketScanner.frame(fin: true, opcode: 9, payload: Array("ping".utf8))
            + WebSocketScanner.frame(fin: false, opcode: 0, payload: Array("3t-va".utf8))
            + WebSocketScanner.frame(fin: true, opcode: 0, payload: Array("lue\"}".utf8))
        for size in 1...input.count {
            let (output, replacements) = try feedInPieces(input, size: size)
            let messages = Self.messages(Self.frames(output))
            #expect(messages.count == 2, "\(size)")
            #expect(messages.first?.opcode == 9)
            #expect(messages.first?.payload == Array("ping".utf8))
            #expect(messages.last?.opcode == 1)
            #expect(
                messages.last.map { String(decoding: $0.payload, as: UTF8.self) }
                    == "{\"t\":\"osm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\"}", "\(size)")
            #expect(replacements == 1)
        }
    }

    @Test func framesAgainWithCorrectLengths() throws {
        let payload = [UInt8](repeating: 0x61, count: 70_000) + Array("s3cr3t-value".utf8)
        let input = WebSocketScanner.frame(fin: true, opcode: 2, payload: payload)
        let (output, _) = try feedInPieces(input, size: 8192)
        let frames = Self.frames(output)
        let message = try #require(Self.messages(frames).first)
        #expect(message.opcode == 2)
        #expect(message.payload.count == 70_000 + 36)
        #expect(frames.reduce(0) { $0 + $1.payload.count } == message.payload.count)
    }

    @Test func emptyFramesAndControlFramesPass() throws {
        let input =
            WebSocketScanner.frame(fin: true, opcode: 1, payload: [])
            + WebSocketScanner.frame(fin: true, opcode: 8, payload: [0x03, 0xE8] + Array("bye".utf8))
        let (output, _) = try feedInPieces(input, size: 1)
        #expect(
            Self.frames(output) == [
                Frame(fin: true, opcode: 1, payload: []),
                Frame(fin: true, opcode: 8, payload: [0x03, 0xE8] + Array("bye".utf8)),
            ])
    }

    @Test func aCloseKeepsItsCodeWhenItsReasonNoLongerFits() throws {
        let reason = [UInt8](repeating: 0x20, count: 100) + Array("s3cr3t-value".utf8)
        let input = WebSocketScanner.frame(fin: true, opcode: 8, payload: [0x03, 0xE8] + reason)
        let (output, _) = try feedInPieces(input, size: 64)
        #expect(Self.frames(output) == [Frame(fin: true, opcode: 8, payload: [0x03, 0xE8])])
    }

    @Test func refusesWhatAServerMustNotSend() {
        let cases: [([UInt8], WebSocketScanner.Failure)] = [
            ([0x81, 0x80, 1, 2, 3, 4], .masked),
            ([0xC1, 0x00], .reservedBits),
            ([0x83, 0x00], .unknownOpcode(3)),
            ([0x09, 0x00], .fragmentedControl),
            ([0x89, 0x7E, 0x00, 0x7E], .controlTooLong),
            ([0x80, 0x00], .continuationWithoutMessage),
            ([0x01, 0x00, 0x81, 0x00], .messageInMessage),
            ([0x81, 0x7E, 0x00, 0x05], .lengthNotMinimal),
            ([0x82, 0x7F, 0x80, 0, 0, 0, 0, 0, 0, 0], .lengthTooLarge),
        ]
        for (bytes, failure) in cases {
            var scanner = WebSocketScanner(patterns: Self.patterns)
            #expect(throws: failure) { _ = try scanner.feed(bytes) }
        }
    }
}
