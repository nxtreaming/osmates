import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesCredentialProxy

@Suite struct HTTPMessageReaderTests {
    func request(_ text: String) throws(HTTPRefusal) -> (head: ProxyRequestHead, framing: BodyFraming, consumed: Int)? {
        try HTTPMessageReader.requestHead(Array(text.utf8)[...])
    }

    func refusal(_ text: String) -> HTTPRefusal? {
        do {
            _ = try request(text)
            return nil
        } catch {
            return error
        }
    }

    @Test func readsAHeadAndItsLength() throws {
        let text = "POST /v1/items?x=1 HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 5\r\nX-Empty:\r\n\r\nhello"
        let read = try #require(try request(text))
        #expect(read.head.method == "POST")
        #expect(read.head.target == "/v1/items?x=1")
        #expect(read.head.fields.map(\.name) == ["Host", "Content-Length", "X-Empty"])
        #expect(read.head.fields[2].value == [])
        #expect(read.framing == .length(5))
        #expect(read.consumed == text.utf8.count - 5)
    }

    @Test func waitsForTheBlankLine() throws {
        #expect(try request("GET / HTTP/1.1\r\nHost: a.example\r\n") == nil)
        #expect(try request("GET / HTTP/1.1\r\nHost: a.example\r\n\r") == nil)
    }

    @Test func takesTheFourTargetFormsAsTheyCame() throws {
        for target in ["/a/b?c", "https://api.example.com/x", "api.example.com:443", "*"] {
            let read = try #require(try request("OPTIONS \(target) HTTP/1.1\r\nHost: a.example\r\n\r\n"))
            #expect(read.head.target == target)
        }
    }

    @Test func chunkedIsTheOnlyCodingTaken() throws {
        let chunked = try #require(try request("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: Chunked\r\n\r\n"))
        #expect(chunked.framing == .chunked)
        #expect(refusal("POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: gzip, chunked\r\n\r\n")?.status == 501)
    }

    @Test func refusesAmbiguousFraming() {
        let cases = [
            "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nTransfer-Encoding: chunked\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3\r\nContent-Length: 3\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 3, 3\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: +3\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: a\r\nContent-Length: 1234567890123456789\r\n\r\n",
            "POST / HTTP/1.1\r\nHost: a\r\nTransfer-Encoding: chunked\r\nTransfer-Encoding: chunked\r\n\r\n",
            "POST / HTTP/1.0\r\nHost: a\r\nTransfer-Encoding: chunked\r\n\r\n",
        ]
        for text in cases {
            #expect(refusal(text)?.status == 400, "\(text)")
        }
    }

    @Test func refusesWhatReadsTwoWays() {
        let cases = [
            "GET / HTTP/1.1\nHost: a\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\nX: y\rz\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\r\nX: y\r\n z\r\n\r\n",
            "GET / HTTP/1.1\r\nHost : a\r\n\r\n",
            "GET / HTTP/1.1\r\nHost: a\u{0}b\r\n\r\n",
            "GET / HTTP/1.1\r\nX: a\u{7}b\r\n\r\n",
            "GET  / HTTP/1.1\r\nHost: a\r\n\r\n",
            "GET / HTTP/1.1 \r\nHost: a\r\n\r\n",
            "GET /a b HTTP/1.1\r\nHost: a\r\n\r\n",
            "G(T / HTTP/1.1\r\nHost: a\r\n\r\n",
            "GET / HTTP/1.1\r\nNo colon\r\n\r\n",
        ]
        for text in cases {
            #expect(refusal(text)?.status == 400, "\(text.debugDescription)")
        }
    }

    @Test func refusesOtherVersionsAndHTTP2() {
        #expect(refusal("GET / HTTP/2.0\r\nHost: a\r\n\r\n")?.status == 505)
        #expect(refusal("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")?.kind == .http2Preface)
        #expect(refusal("GET / HTTX/1.1\r\nHost: a\r\n\r\n")?.status == 400)
    }

    @Test func boundsTheHead() {
        let long = "GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: HTTPMessageReader.maximumHead) + "\r\n\r\n"
        #expect(refusal(long)?.status == 431)
        let many =
            "GET / HTTP/1.1\r\n" + (0...HTTPMessageReader.maximumFields).map { "X-\($0): y\r\n" }.joined() + "\r\n"
        #expect(refusal(many)?.status == 431)
        let unended = "GET / HTTP/1.1\r\nX: " + String(repeating: "a", count: HTTPMessageReader.maximumHead)
        #expect(refusal(unended)?.status == 431)
    }

    @Test func ignoresOneEmptyLineBeforeARequest() throws {
        #expect(try request("\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n")?.head.method == "GET")
        #expect(refusal("\r\n\r\nGET / HTTP/1.1\r\nHost: a\r\n\r\n") != nil)
    }

    @Test func readsResponsesByStatusAndMethod() throws {
        func framing(_ text: String, method: String = "GET") throws -> BodyFraming? {
            try HTTPMessageReader.responseHead(Array(text.utf8)[...], method: method)?.framing
        }
        #expect(try framing("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n") == .length(4))
        #expect(try framing("HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n", method: "HEAD") == BodyFraming.none)
        #expect(try framing("HTTP/1.1 204 No Content\r\n\r\n") == BodyFraming.none)
        #expect(try framing("HTTP/1.1 304 Not Modified\r\nContent-Length: 9\r\n\r\n") == BodyFraming.none)
        #expect(try framing("HTTP/1.1 100 Continue\r\n\r\n") == BodyFraming.none)
        #expect(try framing("HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n") == .chunked)
        #expect(try framing("HTTP/1.1 200 OK\r\n\r\n") == .close)
        #expect(try framing("HTTP/1.1 200\r\n\r\n") == .close)
        #expect(throws: HTTPRefusal.self) {
            try framing("HTTP/1.1 200 OK\r\nContent-Length: 4\r\nTransfer-Encoding: chunked\r\n\r\n")
        }
        #expect(throws: HTTPRefusal.self) { try framing("HTTP/1.1 200 OK\r\nTransfer-Encoding: gzip\r\n\r\n") }
        #expect(throws: HTTPRefusal.self) { try framing("HTTP/2 200 OK\r\n\r\n") }
    }

    @Test func decodesChunksInAnyPieces() throws {
        let body = Array("4;ext=\"a b\"\r\nWiki\r\n5\r\npedia\r\n0\r\nX-Sum: 1\r\n\r\nNEXT".utf8)
        for size in 1...body.count {
            var decoder = ChunkedDecoder()
            var data: [UInt8] = []
            var trailers: [ProxyField]?
            var rest: [UInt8] = []
            var offset = 0
            while offset < body.count {
                let piece = body[offset..<min(offset + size, body.count)]
                offset += size
                let (events, left) = try decoder.feed(piece)
                rest += left
                for event in events {
                    switch event {
                    case .data(let bytes): data += bytes
                    case .end(let fields): trailers = fields
                    }
                }
            }
            #expect(String(decoding: data, as: UTF8.self) == "Wikipedia", "\(size)")
            #expect(trailers == [ProxyField("X-Sum", "1")], "\(size)")
            #expect(String(decoding: rest, as: UTF8.self) == "NEXT", "\(size)")
        }
    }

    @Test func refusesMalformedChunks() {
        let cases = ["-1\r\n", "g\r\n", "4\r\nWikiXX", "4\nWiki\r\n", "10000000000000000\r\n", "4 x\r\n"]
        for text in cases {
            var decoder = ChunkedDecoder()
            #expect(throws: HTTPRefusal.self, "\(text.debugDescription)") {
                _ = try decoder.feed(Array(text.utf8)[...])
            }
        }
    }

    @Test func aChunkedBodyWithoutTrailersEnds() throws {
        var decoder = ChunkedDecoder()
        let (events, rest) = try decoder.feed(Array("0\r\n\r\n".utf8)[...])
        #expect(events == [.end(trailers: [])])
        #expect(rest.isEmpty)
        #expect(decoder.isDone)
    }
}
