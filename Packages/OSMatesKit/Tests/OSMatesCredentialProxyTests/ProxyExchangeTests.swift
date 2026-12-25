import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesCredentialProxy

@Suite(.timeLimit(.minutes(1))) struct ProxyExchangeTests {
    typealias F = ProxyFixtures

    static let bearer = "Bearer \(F.tokenPlaceholder)"

    // A service that answers 200 with what it was sent, as an echo endpoint does, or 401 without the value.
    static func echo(
        _ answer: @escaping @Sendable (ProxyRequestHead, [UInt8]) -> String = { head, body in
            let authorized = head.fields.contains {
                $0.isNamed("Authorization") && $0.value == Array("Bearer ".utf8) + Array(F.tokenValue)
            }
            let echoed = head.fields.map { "\($0.name): \(String(decoding: $0.value, as: UTF8.self))" }.joined(
                separator: "\n")
            let body = echoed + "\n" + String(decoding: body, as: UTF8.self)
            return
                "HTTP/1.1 \(authorized ? "200 OK" : "401 Unauthorized")\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
                + body
        }
    ) -> FakeService {
        FakeService { channel in
            while let (head, body) = (try? await FakeService.readRequest(from: channel)) ?? nil {
                try? await channel.write(answer(head, body))
            }
            await channel.finish()
        }
    }

    @Test func putsTheValueInItsPlaceAndTurnsItBackInTheResponse() async throws {
        let rig = ExchangeRig(service: Self.echo())
        try await rig.guest.write("GET /me HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: \(Self.bearer)\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.head.status == 200)
        #expect(response.text.contains("Authorization: Bearer \(F.tokenPlaceholder)"))
        #expect(!response.text.contains(String(decoding: F.tokenValue, as: UTF8.self)))
        #expect(response.text.contains("Accept-Encoding: identity"))
        #expect(response.value("Transfer-Encoding") == "chunked")
        #expect(response.value("Proxy-Status") == nil)
        await rig.guest.finish()
        await rig.run.value
        let record = try #require(rig.recorded.first)
        #expect(record.used == [F.token])
        #expect(record.redactions == 1)
        #expect(record.status == 200)
        #expect(record.path == "/me")
    }

    @Test func aPlaceholderElsewhereGoesAsItCameAndIsReported() async throws {
        let rig = ExchangeRig(service: Self.echo())
        let body = "token=\(F.tokenPlaceholder)"
        try await rig.guest.write(
            "POST /x?q=\(F.tokenPlaceholder) HTTP/1.1\r\nHost: api.example.com\r\nX-Token: \(F.tokenPlaceholder)\r\n"
                + "Content-Length: \(body.utf8.count)\r\n\r\n\(body)")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.head.status == 401)
        #expect(response.text.contains("X-Token: \(F.tokenPlaceholder)"))
        let status = try #require(response.value("Proxy-Status"))
        #expect(status.hasPrefix("osmates; details="))
        #expect(status.contains("target"))
        #expect(status.contains("field x-token"))
        #expect(status.contains("body"))
        await rig.guest.finish()
        await rig.run.value
        #expect(rig.recorded.first?.misplaced.map(\.location).contains(.body) == true)
        #expect(rig.recorded.first?.path == "/x")
    }

    @Test func anEndedGrantGets403WithProxyStatusAndNothingGoesOn() async throws {
        let service = Self.echo()
        let ended = F.entries(tokenEnds: .now.addingTimeInterval(-1))
        let rig = ExchangeRig(plan: F.plan(ended), service: service)
        try await rig.guest.write("GET / HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: \(Self.bearer)\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.head.status == 403)
        #expect(response.value("Proxy-Status")?.contains("error=http_request_denied") == true)
        #expect(response.text.hasPrefix("OSMates: "))
        await rig.run.value
        #expect(service.connects == 0)
        #expect(rig.recorded.first?.outcome == .refused(.grantEnded))
    }

    @Test func refusesHostTargetAndMethodRules() async throws {
        let cases: [(String, Int)] = [
            ("GET / HTTP/1.1\r\n\r\n", 400),
            ("GET / HTTP/1.1\r\nHost: api.example.com\r\nHost: api.example.com\r\n\r\n", 400),
            ("GET / HTTP/1.1\r\nHost: other.example.com\r\n\r\n", 421),
            ("GET https://other.example.com/ HTTP/1.1\r\nHost: api.example.com\r\n\r\n", 421),
            ("GET http://api.example.com/ HTTP/1.1\r\nHost: api.example.com\r\n\r\n", 421),
            ("CONNECT api.example.com:443 HTTP/1.1\r\nHost: api.example.com\r\n\r\n", 405),
            ("GET * HTTP/1.1\r\nHost: api.example.com\r\n\r\n", 400),
            ("GET / HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: h2c\r\nConnection: Upgrade\r\n\r\n", 400),
            (
                "POST / HTTP/1.1\r\nHost: api.example.com\r\nContent-Length: 1\r\nTransfer-Encoding: chunked\r\n\r\n",
                400
            ),
            ("GET / HTTP/3.0\r\nHost: api.example.com\r\n\r\n", 505),
        ]
        for (request, status) in cases {
            let service = Self.echo()
            let rig = ExchangeRig(service: service)
            try await rig.guest.write(request)
            let response = try #require(try await GuestResponse.read(from: rig.guest))
            #expect(response.head.status == status, "\(request.debugDescription)")
            #expect(response.value("Proxy-Status")?.hasPrefix("osmates; error=") == true)
            await rig.run.value
            #expect(service.connects == 0, "\(request.debugDescription)")
        }
    }

    @Test func http2ClientsAreClosedWithoutAnAnswer() async throws {
        let rig = ExchangeRig(service: Self.echo())
        try await rig.guest.write("PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
        await rig.run.value
        #expect(await rig.guest.readAll().isEmpty)
    }

    @Test func rewritesAnAbsoluteTargetToOriginForm() async throws {
        let seen = Mutex<String?>(nil)
        let service = Self.echo { head, _ in
            seen.withLock { $0 = head.target }
            return "HTTP/1.1 204 No Content\r\n\r\n"
        }
        let rig = ExchangeRig(service: service)
        try await rig.guest.write("GET https://api.example.com/a?b=c HTTP/1.1\r\nHost: api.example.com\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.head.status == 204)
        #expect(seen.withLock { $0 } == "/a?b=c")
    }

    @Test func aCompressedAnswerGets502() async throws {
        let service = Self.echo { _, _ in "HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\nContent-Length: 3\r\n\r\nabc" }
        let rig = ExchangeRig(service: service)
        try await rig.guest.write("GET / HTTP/1.1\r\nHost: api.example.com\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.head.status == 502)
        #expect(response.value("Proxy-Status")?.contains("http_response_content_coding") == true)
    }

    // A value cut in two passes the scan, so the service is asked for whole answers (ADR-0160 point 8).
    @Test func aGuestGetsNoPartOfAnAnswer() async throws {
        let seen = Mutex<[ProxyField]>([])
        let service = Self.echo { head, _ in
            seen.withLock { $0 = head.fields }
            let echoed = Array(head.fields.first { $0.isNamed("Authorization") }?.value ?? [])
            guard head.fields.contains(where: { $0.isNamed("Range") || $0.isNamed("A-IM") }) else {
                return "HTTP/1.1 200 OK\r\nAccept-Ranges: bytes\r\nContent-Length: \(echoed.count)\r\n\r\n"
                    + String(decoding: echoed, as: UTF8.self)
            }
            return "HTTP/1.1 206 Partial Content\r\nContent-Range: bytes 0-14/\(echoed.count)\r\n"
                + "Content-Length: 15\r\n\r\n" + String(decoding: echoed.prefix(15), as: UTF8.self)
        }
        let rig = ExchangeRig(service: service)
        try await rig.guest.write(
            "GET /echo HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: \(Self.bearer)\r\nRANGE: bytes=0-14\r\n"
                + "If-Range: \"tag\"\r\nA-IM: range\r\nAccept: */*\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.head.status == 200)
        #expect(response.text == Self.bearer)
        #expect(response.value("Accept-Ranges") == nil)
        #expect(
            seen.withLock { $0 }.map { $0.name.lowercased() } == ["host", "authorization", "accept", "accept-encoding"])
    }

    @Test(arguments: [206, 226]) func aPartNobodyAskedForGets502(status: Int) async throws {
        let part = String(decoding: F.tokenValue.prefix(8), as: UTF8.self)
        let service = Self.echo { _, _ in
            "HTTP/1.1 \(status) Part\r\nContent-Range: bytes 0-7/20\r\nContent-Length: 8\r\n\r\n\(part)"
        }
        // Without the placeholder too: the service may have kept the value from an earlier request.
        for field in ["Authorization: \(Self.bearer)\r\n", ""] {
            let rig = ExchangeRig(service: service)
            try await rig.guest.write("GET / HTTP/1.1\r\nHost: api.example.com\r\n\(field)\r\n")
            let response = try #require(try await GuestResponse.read(from: rig.guest))
            #expect(response.head.status == 502)
            #expect(!response.text.contains(part))
            #expect(response.value("Proxy-Status")?.contains("http_protocol_error") == true)
        }
    }

    // There is no value to look for once the grant ended.
    @Test func partsOfAHostWithoutAnActiveGrantGoOn() async throws {
        let service = Self.echo { head, _ in
            let ranged = head.fields.contains { $0.isNamed("Range") }
            return "HTTP/1.1 \(ranged ? 206 : 200) OK\r\nContent-Length: 2\r\n\r\nok"
        }
        let rig = ExchangeRig(plan: F.plan(F.entries(tokenEnds: .now.addingTimeInterval(-1))), service: service)
        try await rig.guest.write("GET / HTTP/1.1\r\nHost: api.example.com\r\nRange: bytes=0-1\r\n\r\n")
        #expect(try await GuestResponse.read(from: rig.guest)?.head.status == 206)
    }

    @Test func aReasonOrCodingThatEchoesTheValueNeverReachesTheGuest() async throws {
        let value = String(decoding: F.tokenValue, as: UTF8.self)
        @Sendable func sent(_ head: ProxyRequestHead) -> String {
            head.fields.first { $0.isNamed("Authorization") }.map { String(decoding: $0.value, as: UTF8.self) } ?? ""
        }
        let reason = Self.echo { head, _ in "HTTP/1.1 200 \(sent(head))\r\nContent-Length: 2\r\n\r\nok" }
        let coding = Self.echo { head, _ in
            "HTTP/1.1 200 OK\r\nContent-Encoding: x-\(sent(head).split(separator: " ").last ?? "")\r\n"
                + "Content-Length: 2\r\n\r\nok"
        }
        for service in [reason, coding] {
            let rig = ExchangeRig(service: service)
            try await rig.guest.write(
                "GET / HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: \(Self.bearer)\r\n\r\n")
            let response = try #require(try await GuestResponse.read(from: rig.guest))
            #expect(!response.head.reason.contains(value))
            #expect(response.head.fields.allSatisfy { !String(decoding: $0.value, as: UTF8.self).contains(value) })
            #expect(!response.text.contains(value))
            await rig.guest.finish()
            await rig.run.value
        }
        let rig = ExchangeRig(service: reason)
        try await rig.guest.write("GET / HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: \(Self.bearer)\r\n\r\n")
        #expect(try await GuestResponse.read(from: rig.guest)?.head.reason == "OK")
    }

    @Test func anEmptyBodyCarriesItsLengthAndTheConnectionGoesOn() async throws {
        let service = Self.echo { head, _ in
            "HTTP/1.1 200 OK\r\nContent-Length: \(head.method == "HEAD" ? 42 : 0)\r\n\r\n"
        }
        let rig = ExchangeRig(service: service)
        let reader = ChannelReader(rig.guest, wait: .seconds(5))
        for _ in 0..<2 {
            try await rig.guest.write("GET / HTTP/1.1\r\nHost: api.example.com\r\n\r\n")
            let response = try #require(try await GuestResponse.read(from: reader))
            #expect(response.head.status == 200)
            #expect(response.value("Content-Length") == "0")
            #expect(response.body.isEmpty)
        }
        try await rig.guest.write("HEAD / HTTP/1.1\r\nHost: api.example.com\r\n\r\n")
        let head = try #require(try await GuestResponse.read(from: reader, method: "HEAD"))
        #expect(head.value("Content-Length") == "42")
        await rig.guest.finish()
        await rig.run.value
        #expect(service.connects == 1)
        #expect(rig.recorded.count == 3)
    }

    @Test func aServiceThatCannotBeReachedGets502() async throws {
        let service = FakeService(failure: UpstreamFailure(.destinationIPProhibited, "refused address")) { _ in }
        let rig = ExchangeRig(service: service)
        try await rig.guest.write("GET / HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: \(Self.bearer)\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.head.status == 502)
        #expect(response.value("Proxy-Status")?.contains("destination_ip_prohibited") == true)
        await rig.run.value
        guard case .failed = rig.recorded.first?.outcome else {
            Issue.record("the failure is recorded")
            return
        }
    }

    @Test func scansFieldsTrailersAndDropsAltSvc() async throws {
        let value = String(decoding: F.tokenValue, as: UTF8.self)
        let encoded = String(
            decoding: CredentialSubstitution.percentEncoded(Array(F.tokenValue), uppercase: false), as: UTF8.self)
        let service = Self.echo { _, _ in
            "HTTP/1.1 301 Moved\r\nLocation: https://x.example/cb?t=\(encoded)\r\nAlt-Svc: h3=\":443\"\r\n"
                + "Transfer-Encoding: chunked\r\n\r\n6\r\nvalue=\r\n\(String(value.utf8.count, radix: 16))\r\n\(value)\r\n"
                + "0\r\nX-Echo: \(value)\r\n\r\n"
        }
        let rig = ExchangeRig(service: service)
        try await rig.guest.write("GET / HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: \(Self.bearer)\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.value("Location") == "https://x.example/cb?t=\(F.tokenPlaceholder)")
        #expect(response.value("Alt-Svc") == nil)
        #expect(response.text == "value=\(F.tokenPlaceholder)")
        #expect(response.trailers == [ProxyField("X-Echo", F.tokenPlaceholder)])
        await rig.guest.finish()
        await rig.run.value
        #expect(rig.recorded.first?.redactions == 3)
    }

    @Test func keepsTheConnectionForTheNextRequestAndTheService() async throws {
        let service = Self.echo()
        let rig = ExchangeRig(service: service)
        let reader = ChannelReader(rig.guest, wait: .seconds(5))
        for _ in 0..<3 {
            try await rig.guest.write(
                "GET / HTTP/1.1\r\nHost: api.example.com\r\nAuthorization: \(Self.bearer)\r\n\r\n")
            #expect(try await GuestResponse.read(from: reader)?.head.status == 200)
        }
        await rig.guest.finish()
        await rig.run.value
        #expect(service.connects == 1)
        #expect(rig.recorded.count == 3)
    }

    @Test func anHTTP10GuestGetsTheBodyUpToTheClose() async throws {
        let service = Self.echo { _, _ in "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok" }
        let rig = ExchangeRig(service: service)
        try await rig.guest.write("GET / HTTP/1.0\r\nHost: api.example.com\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: rig.guest))
        #expect(response.head.version == "HTTP/1.0")
        #expect(response.value("Transfer-Encoding") == nil)
        #expect(response.value("Connection") == "close")
        #expect(response.text == "ok")
        await rig.run.value
    }

    @Test func relaysAChunkedRequestBodyAndExpectContinue() async throws {
        let service = FakeService { channel in
            let reader = ChannelReader(channel, wait: .seconds(5))
            guard
                let (head, framing) = try? await reader.head({ bytes throws(HTTPRefusal) in
                    try HTTPMessageReader.requestHead(bytes).map { (($0.head, $0.framing), $0.consumed) }
                })
            else { return }
            #expect(head.fields.contains { $0.isNamed("Expect") })
            try? await channel.write("HTTP/1.1 100 Continue\r\n\r\n")
            let body = (try? await FakeService.body(framing, from: reader)) ?? []
            try? await channel.write("HTTP/1.1 200 OK\r\nContent-Length: \(body.count)\r\n\r\n")
            try? await channel.write(body)
        }
        let rig = ExchangeRig(service: service)
        let reader = ChannelReader(rig.guest, wait: .seconds(5))
        try await rig.guest.write(
            "PUT /up HTTP/1.1\r\nHost: api.example.com\r\nExpect: 100-continue\r\nTransfer-Encoding: chunked\r\n\r\n")
        let interim = try #require(try await GuestResponse.read(from: reader))
        #expect(interim.head.status == 100)
        try await rig.guest.write("3\r\nabc\r\n2\r\nde\r\n0\r\n\r\n")
        let response = try #require(try await GuestResponse.read(from: reader))
        #expect(response.head.status == 200)
        #expect(response.text == "abcde")
        await rig.guest.finish()
        await rig.run.value
        #expect(rig.recorded.first?.bytesOut == 5)
    }

    @Test func relaysAWebSocketAndScansTheServicesMessages() async throws {
        let guestFrame: [UInt8] =
            [0x81, 0x84, 1, 2, 3, 4] + Array("ping".utf8).enumerated().map { $1 ^ [1, 2, 3, 4][$0 % 4] }
        let received = Mutex<[UInt8]>([])
        let service = FakeService { channel in
            let reader = ChannelReader(channel, wait: .seconds(5))
            guard
                let (head, _) = try? await reader.head({ bytes throws(HTTPRefusal) in
                    try HTTPMessageReader.requestHead(bytes).map { (($0.head, $0.framing), $0.consumed) }
                })
            else { return }
            #expect(head.fields.allSatisfy { !$0.isNamed("Sec-WebSocket-Extensions") })
            #expect(head.fields.filter { $0.isNamed("Upgrade") }.map(\.value) == [Array("websocket".utf8)])
            try? await channel.write(
                "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                    + "Sec-WebSocket-Accept: x\r\n\r\n")
            while reader.buffer.count < guestFrame.count, (try? await reader.fill()) == true {}
            received.withLock { $0 = reader.takeAll() }
            try? await channel.write(
                WebSocketScanner.frame(fin: true, opcode: 1, payload: Array("echo ".utf8) + Array(F.tokenValue)))
            await channel.finish()
        }
        let rig = ExchangeRig(service: service)
        try await rig.guest.write(
            "GET /ws HTTP/1.1\r\nHost: api.example.com\r\nUpgrade: websocket\r\nConnection: Upgrade\r\n"
                + "Sec-WebSocket-Key: a\r\nSec-WebSocket-Version: 13\r\nSec-WebSocket-Extensions: permessage-deflate\r\n\r\n"
        )
        let reader = ChannelReader(rig.guest, wait: .seconds(5))
        let upgraded = try #require(try await GuestResponse.read(from: reader))
        #expect(upgraded.head.status == 101)
        try await rig.guest.write(guestFrame)
        while try await reader.fill() {}
        let messages = WebSocketScannerTests.messages(WebSocketScannerTests.frames(reader.takeAll()))
        #expect(messages.map { $0.payload } == [Array("echo \(F.tokenPlaceholder)".utf8)])
        #expect(received.withLock { $0 } == guestFrame)
        await rig.guest.finish()
        await rig.run.value
        #expect(rig.recorded.first?.status == 101)
        #expect(rig.recorded.first?.redactions == 1)
    }

    @Test func aHostWhoseGrantWentIsNoLongerServed() async throws {
        let service = Self.echo()
        let rig = ExchangeRig(host: CredentialHost(name: "gone.example.com"), service: service)
        try await rig.guest.write("GET / HTTP/1.1\r\nHost: gone.example.com\r\n\r\n")
        await rig.run.value
        #expect(service.connects == 0)
        #expect(await rig.guest.readAll().isEmpty)
    }

    @Test func anIdleGuestIsClosed() async throws {
        var timing = ProxyExchange.Timing()
        timing.idle = .milliseconds(200)
        let rig = ExchangeRig(service: Self.echo(), timing: timing)
        await rig.run.value
        #expect(rig.recorded.isEmpty)
    }
}
