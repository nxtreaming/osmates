import Foundation
import OSMatesDomain
import OSMatesTesting
import Testing

@testable import OSMatesCredentialProxy

// What osmatesd's credential proxy reads of a guest and of a service: request and response heads with their chunked
// bodies, and the service's WebSocket frames (ADR-0103, ADR-0160).
enum CredentialProxyFuzzTargets {
    static let all: [FuzzTarget] = [CredentialHTTPFuzz.target, CredentialWebSocketFuzz.target]
    static let names = all.map(\.name)

    static func named(_ name: String) -> FuzzTarget {
        guard let target = all.first(where: { $0.name == name }) else { fatalError("no fuzz target named \(name)") }
        return target
    }
}

@Suite struct CredentialProxyFuzzTests {
    @Test(
        .timeLimit(.minutes(FuzzCampaign.timeLimitMinutes(of: CredentialProxyFuzzTargets.names))),
        arguments: CredentialProxyFuzzTargets.names)
    func survives(_ name: String) async throws {
        guard let campaign = try FuzzCampaign.make(for: CredentialProxyFuzzTargets.named(name)) else { return }
        let survived = await FuzzCampaign.slots.run {
            await #expect(processExitsWith: .success) { [campaign = campaign as FuzzCampaign] in
                FuzzRunner.run(CredentialProxyFuzzTargets.named(campaign.target), campaign)
            } != nil
        }
        guard survived else {
            let finding = try FuzzRunner.finding(of: campaign)
            Attachment.record(finding.input, named: "\(name)-\(finding.kind.rawValue).bin")
            Attachment.record(finding.standardError, named: "\(name)-stderr.txt")
            Issue.record(Comment(rawValue: finding.issue))
            return
        }
        if campaign.seconds != nil {
            for line in FuzzRunner.summary(of: campaign) { print(line) }
        }
        FuzzRunner.removeWork(of: campaign)
    }

    @Test(.enabled(if: FuzzCampaign.replay != nil)) func replays() throws {
        guard let (name, file) = FuzzCampaign.replay, CredentialProxyFuzzTargets.names.contains(name) else { return }
        try FuzzRunner.replay(CredentialProxyFuzzTargets.named(name), file: file)
    }

    @Test(.enabled(if: FuzzCampaign.writesSeeds)) func writesSeeds() throws {
        for target in CredentialProxyFuzzTargets.all {
            try FuzzCorpus.write(target.seeds, of: target.name)
        }
    }

    @Test func everyTargetHasACorpus() throws {
        for name in CredentialProxyFuzzTargets.names {
            #expect(try !FuzzCorpus.inputs(of: name).isEmpty, "\(name)")
        }
    }

    @Test func everyCorpusHasATarget() throws {
        #expect(FuzzCorpus.suites["CredentialProxyFuzzTests"] == CredentialProxyFuzzTargets.names)
    }
}

// A request or a response in pieces the input picks, its head and then its chunked body: none traps, a head read
// consumes no more than it was given, a read's fields carry no CR, LF or NUL, a body never yields more than it came
// with, and the head written on reads back whole.
enum CredentialHTTPFuzz {
    static let target = FuzzTarget(
        name: "credential-http-messages", maximumSize: 16384,
        tokens: [
            "\r\n", "Host: ", "Content-Length: ", "Transfer-Encoding: chunked", "https://", "GET ", "POST ",
            "HTTP/1.1", "HTTP/1.0", "Connection: ", "Upgrade: websocket", "0\r\n\r\n", ";ext=1",
        ].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let response = input.flag()
        let piece = Int(input.integer(UInt16.self)) % 512 + 1
        let data = input.rest()
        var held: [UInt8] = []
        var offset = 0
        var framing: BodyFraming?
        var head: ProxyRequestHead?
        while offset < data.count, framing == nil {
            held += data[offset..<min(offset + piece, data.count)]
            offset += piece
            do {
                if response {
                    if let read = try HTTPMessageReader.responseHead(held[...], method: "GET") {
                        guard read.consumed <= held.count else {
                            fatalError("credential-http-messages: a head past its bytes")
                        }
                        check(read.head.fields)
                        framing = read.framing
                        held.removeFirst(read.consumed)
                    }
                } else if let read = try HTTPMessageReader.requestHead(held[...]) {
                    guard read.consumed <= held.count else {
                        fatalError("credential-http-messages: a head past its bytes")
                    }
                    check(read.head.fields)
                    framing = read.framing
                    head = read.head
                    held.removeFirst(read.consumed)
                }
            } catch {
                return
            }
        }
        if let head {
            let written = HTTPMessageWriter.upstreamRequest(
                head, host: CredentialHost(name: "api.example.com"), framing: framing ?? .none,
                upgradesToWebSocket: false)
            guard (try? HTTPMessageReader.requestHead(written[...])) != nil else {
                fatalError("credential-http-messages: a written head that does not read")
            }
        }
        guard framing == .chunked else { return }
        var decoder = ChunkedDecoder()
        var rest = held + data[min(offset, data.count)...]
        var yielded = 0
        let total = rest.count
        while !rest.isEmpty, !decoder.isDone {
            let next = Array(rest.prefix(piece))
            rest.removeFirst(next.count)
            guard let (events, _) = try? decoder.feed(next[...]) else { return }
            for case .data(let bytes) in events { yielded += bytes.count }
            if yielded > total { fatalError("credential-http-messages: a body longer than its bytes") }
        }
    }

    static func check(_ fields: [ProxyField]) {
        for field in fields where field.value.contains(where: { $0 == 13 || $0 == 10 || $0 == 0 }) {
            fatalError("credential-http-messages: a field value with a line break")
        }
    }

    static var seeds: [FuzzSeed] {
        func program(_ response: Bool, _ piece: UInt16, _ text: String) -> [UInt8] {
            var program = FuzzProgram()
            program.flag(response)
            program.integer(piece)
            program.rest(Array(text.utf8))
            return program.bytes
        }
        return [
            FuzzSeed(
                "get", program(false, 7, "GET /me HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: Bearer x\r\n\r\n")
            ),
            FuzzSeed(
                "chunked",
                program(
                    false, 5,
                    "POST /up HTTP/1.1\r\nHost: api.example.com\r\nTransfer-Encoding: chunked\r\n\r\n"
                        + "4;a=b\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Sum: 1\r\n\r\n")),
            FuzzSeed(
                "length-and-coding",
                program(
                    false, 511,
                    "POST / HTTP/1.1\r\nHost: a.example\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\nabc")),
            FuzzSeed(
                "absolute",
                program(false, 64, "GET https://api.example.com:443/x?y HTTP/1.1\r\nHost: api.example.com\r\n\r\n")),
            FuzzSeed("preface", program(false, 3, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")),
            FuzzSeed(
                "response",
                program(
                    true, 9,
                    "HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\nTrailer: X-Echo\r\n\r\n3\r\nabc\r\n0\r\nX-Echo: 1\r\n\r\n"
                )),
            FuzzSeed("interim", program(true, 100, "HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 204 No Content\r\n\r\n")),
        ]
    }
}

// A service's frames in pieces: none traps, every frame written on reads back with its length, and a message's frames
// carry no more than the scanner was given and its replacements add.
enum CredentialWebSocketFuzz {
    static let pattern = CredentialSubstitution.ResponsePattern(
        match: Array("s3cr3t".utf8), replacement: Array("osm_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa".utf8))

    static let target = FuzzTarget(
        name: "credential-websocket-frames", maximumSize: 8192, words: [0, 125, 126, 127, 0xFFFF, 0x81, 0x88],
        tokens: [Array("s3cr3t".utf8)], seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let piece = Int(input.integer(UInt16.self)) % 1024 + 1
        let data = input.rest()
        var scanner = WebSocketScanner(patterns: [pattern])
        var output: [UInt8] = []
        var offset = 0
        while offset < data.count {
            guard let out = try? scanner.feed(Array(data[offset..<min(offset + piece, data.count)])) else { break }
            output += out
            offset += piece
        }
        var index = 0
        while index < output.count {
            guard index + 2 <= output.count else { fatalError("credential-websocket-frames: a cut frame header") }
            var length = Int(output[index + 1] & 0x7F)
            var header = 2
            if length == 126 {
                length = Int(output[index + 2]) << 8 | Int(output[index + 3])
                header = 4
            } else if length == 127 {
                length = output[(index + 2)..<(index + 10)].reduce(0) { $0 << 8 | Int($1) }
                header = 10
            }
            guard output[index + 1] & 0x80 == 0 else { fatalError("credential-websocket-frames: a masked frame") }
            index += header + length
            if index > output.count { fatalError("credential-websocket-frames: a frame past its bytes") }
        }
        let growth = pattern.replacement.count - pattern.match.count
        if output.count > data.count * (1 + growth) + 14 * (data.count + 1) {
            fatalError("credential-websocket-frames: more out than in")
        }
    }

    static var seeds: [FuzzSeed] {
        func program(_ piece: UInt16, _ bytes: [UInt8]) -> [UInt8] {
            var program = FuzzProgram()
            program.integer(piece)
            program.rest(bytes)
            return program.bytes
        }
        return [
            FuzzSeed(
                "text", program(3, WebSocketScanner.frame(fin: true, opcode: 1, payload: Array("a s3cr3t b".utf8)))),
            FuzzSeed(
                "fragments",
                program(
                    2,
                    WebSocketScanner.frame(fin: false, opcode: 2, payload: Array("s3c".utf8))
                        + WebSocketScanner.frame(fin: true, opcode: 9, payload: [])
                        + WebSocketScanner.frame(fin: true, opcode: 0, payload: Array("r3t".utf8)))),
            FuzzSeed(
                "long",
                program(700, WebSocketScanner.frame(fin: true, opcode: 2, payload: [UInt8](repeating: 7, count: 300)))),
            FuzzSeed(
                "close",
                program(1, WebSocketScanner.frame(fin: true, opcode: 8, payload: [3, 232] + Array("bye".utf8)))),
        ]
    }
}
