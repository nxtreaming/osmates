import CoreGraphics
import CryptoKit
import Foundation
import ImageIO
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesGuestAgent

// The clipboard methods of protocol 2 (ADR-0045), against an agent that answers as a script says.
@Suite(.timeLimit(.minutes(1))) struct GuestAgentClientClipboardTests {
    static func sha256(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static let folder = "C:\\Users\\me\\AppData\\Local\\Temp\\OSMates Clipboard"

    static func state(sequence: Int = 4, text: Data? = nil, extra: [String: Any] = [:]) -> [String: Any] {
        var state: [String: Any] = [
            "sequence": sequence, "origin": "guest", "concealed": false, "user": "me", "folder": folder,
        ]
        if let text {
            state["text"] = ["bytes": text.count, "sha256": sha256(text)]
        }
        return state.merging(extra) { $1 }
    }

    // What a scripted agent was asked, in order.
    final class Requests: Sendable {
        private let log = Mutex<[(method: String, params: [String: String], json: Data, data: Data)]>([])

        func record(_ method: String, _ params: [String: Any], _ data: Data) {
            let json = (try? JSONSerialization.data(withJSONObject: params)) ?? Data()
            log.withLock { $0.append((method, params.mapValues { "\($0)" }, json, data)) }
        }

        var methods: [String] { log.withLock { $0.map(\.method) } }
        var all: [(method: String, params: [String: String], json: Data, data: Data)] { log.withLock { $0 } }

        // The params of each set, as the agent got them.
        func sets() throws -> [SetParams] {
            try all.filter { $0.method == "clipboard/set" }.map {
                try JSONDecoder().decode(SetParams.self, from: $0.json)
            }
        }
    }

    struct SetParams: Decodable {
        struct Range: Decodable, Equatable {
            var offset: Int
            var length: Int
            var width: Int?
            var height: Int?
        }

        var origin: String
        var concealed: Bool
        var stage: Int?
        var text: Range?
        var png: Range?
        var image: Range?
        var files: [String]?
    }

    @Test func watchesTheClipboard() async throws {
        let requests = Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            return .send([
                ScriptedAgent.result(
                    id,
                    Self.state(
                        text: Data("hi".utf8),
                        extra: ["files": ["count": 1001, "bytes": 5, "digest": NSNull()], "concealed": true]))
            ])
        }
        let client = try await agent.connect()

        let state = try await client.watchClipboard(after: 3, waiting: .seconds(2))

        #expect(requests.all.first?.params == ["after": "3", "waitMs": "2000"])
        #expect(state.sequence == 4 && state.origin == .guest && state.isConcealed && state.user == "me")
        #expect(state.folder == Self.folder)
        #expect(state.text == GuestClipboardState.Text(bytes: 2, digest: Self.sha256(Data("hi".utf8))))
        #expect(state.files == GuestClipboardState.Files(count: 1001, bytes: 5, digest: nil))
        #expect(state.fitting().leftOut.map(\.part) == [.files], "a part over the limits is no violation")
        #expect(client.isConnected)
    }

    @Test func readsAPartFourChunksAtATime() async throws {
        let text = Data(String(repeating: "Xin chào ", count: 150_000).utf8)
        let requests = Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            let offset = params["offset"] as? Int ?? 0
            let length = params["length"] as? Int ?? 0
            let chunk = text.subdata(in: min(offset, text.count)..<min(offset + length, text.count))
            return .send([
                ScriptedAgent.result(id, ["total": text.count, "sha256": Self.sha256(text)], data: chunk)
            ])
        }
        let client = try await agent.connect()
        let state = GuestClipboardState(
            sequence: 4, origin: .guest, user: "me", folder: Self.folder,
            text: .init(bytes: UInt64(text.count), digest: Self.sha256(text)))
        try state.validate()

        let content = try await client.readClipboard(.text, of: state)

        #expect(content.text.map { Data($0.utf8) } == text)
        let offsets = requests.all.compactMap { Int($0.params["offset"] ?? "") }
        #expect(offsets.sorted() == Array(stride(from: 0, to: text.count, by: 512 * 1024)))
        #expect(requests.all.allSatisfy { $0.params["sequence"] == "4" && $0.params["part"] == "text" })
    }

    // The guest is untrusted: an answer beyond what was asked or the limits closes the connection.
    @Test(arguments: ["total", "length", "digest", "count", "image"])
    func closesOnAReplyOverTheLimits(_ fault: String) async throws {
        let text = Data("abc".utf8)
        let agent = try ScriptedAgent { id, method, _, _ in
            switch (method, fault) {
            case ("clipboard/watch", "image"):
                .send([
                    ScriptedAgent.result(
                        id,
                        Self.state(extra: ["image": ["width": 1, "height": 1, "sha256": Self.sha256(Data(count: 8))]]))
                ])
            case ("clipboard/read", "image"):
                .send([
                    ScriptedAgent.result(id, ["total": 8, "sha256": Self.sha256(Data(count: 8))], data: Data(count: 8))
                ])
            case ("clipboard/watch", "count"):
                .send([
                    ScriptedAgent.result(
                        id, Self.state(extra: ["files": ["count": 1, "bytes": 3, "digest": Self.sha256(text)]]))
                ])
            case ("clipboard/read", "count"):
                .send([
                    ScriptedAgent.result(
                        id, ["total": 3, "sha256": Self.sha256(text)], data: Data("abc".utf8))
                ])
            case ("clipboard/read", "total"):
                .send([ScriptedAgent.result(id, ["total": 99, "sha256": Self.sha256(text)], data: text)])
            case ("clipboard/read", "length"):
                .send([ScriptedAgent.result(id, ["total": 3, "sha256": Self.sha256(text)], data: text + text)])
            default:
                .send([ScriptedAgent.result(id, ["total": 3, "sha256": Self.sha256(Data("abd".utf8))], data: text)])
            }
        }
        let client = try await agent.connect()

        if fault == "count" {
            let state = try await client.watchClipboard(after: nil, waiting: .zero)
            await #expect(throws: ServiceError.self) { _ = try await client.readClipboard(.files, of: state) }
        } else if fault == "image" {
            let state = try await client.watchClipboard(after: nil, waiting: .zero)
            await #expect(throws: ServiceError.self) { _ = try await client.readClipboard(.image, of: state) }
        } else {
            let state = GuestClipboardState(
                sequence: 4, origin: .guest, user: "me", folder: Self.folder,
                text: .init(bytes: 3, digest: Self.sha256(text)))
            await #expect(throws: ServiceError.self) { _ = try await client.readClipboard(.text, of: state) }
        }
        #expect(!client.isConnected)
    }

    @Test func refusesAStateThatCouldNotBeTheAgents() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.result(id, Self.state(extra: ["origin": "elsewhere"]))])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.self) { _ = try await client.watchClipboard(after: nil, waiting: .zero) }
        #expect(!client.isConnected)
    }

    @Test func mapsAChangedClipboard() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32009, message: "the clipboard changed since sequence 4")])
        }
        let client = try await agent.connect()
        let state = GuestClipboardState(
            sequence: 4, origin: .guest, user: "me", folder: Self.folder,
            text: .init(bytes: 3, digest: Self.sha256(Data("abc".utf8))))

        await #expect(throws: ServiceError.clipboardChanged) { _ = try await client.readClipboard(.text, of: state) }
        #expect(client.isConnected)
    }

    // Windows keeps the clipboard from the agent while the screen is locked, which -32008 names.
    @Test func mapsALockedScreen() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([
                ScriptedAgent.error(
                    id, code: -32008, message: "me's screen is locked", details: ["user": "me", "locked": true])
            ])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.guestScreenLocked(machine: nil, user: "me")) {
            _ = try await client.watchClipboard(after: nil, waiting: .zero)
        }
        await #expect(throws: ServiceError.guestScreenLocked(machine: nil, user: "me")) {
            _ = try await client.setClipboard(ClipboardContent(text: "x"), origin: .host, concealed: false)
        }
        #expect(
            ServiceError.guestScreenLocked(machine: nil, user: "me").naming("win").explanation.actions == [
                .signIn(machine: "win", locked: true)
            ])
        #expect(client.isConnected)
    }

    @Test func refusesALockWithoutItsUser() async throws {
        let agent = try ScriptedAgent { id, _, _, _ in
            .send([ScriptedAgent.error(id, code: -32008, message: "locked", details: ["locked": true])])
        }
        let client = try await agent.connect()

        await #expect(throws: ServiceError.self) { _ = try await client.watchClipboard(after: nil, waiting: .zero) }
        #expect(!client.isConnected)
    }

    // The writes of one set all come before the next set's.
    @Test func stagesAndSetsOneAtATime() async throws {
        let requests = Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            return method == "clipboard/set"
                ? .send([ScriptedAgent.result(id, ["sequence": 9])])
                : .send([ScriptedAgent.result(id, [String: Any]())])
        }
        let client = try await agent.connect()
        let text = String(repeating: "a", count: 512 * 1024 + 5)

        async let first = client.setClipboard(ClipboardContent(text: text), origin: .host, concealed: false)
        async let second = client.setClipboard(
            ClipboardContent(text: "two", files: ["C:\\a.txt"]), origin: .mac, concealed: true)
        let sequences = try await [first, second]

        #expect(sequences == [9, 9])
        let methods = requests.methods
        let sets = methods.indices.filter { methods[$0] == "clipboard/set" }
        #expect(sets.count == 2)
        let between = methods[(sets[0] + 1)..<sets[1]]
        #expect(between.allSatisfy { $0 == "clipboard/write" } && !between.isEmpty)
        let params = try requests.sets()
        let mac = try #require(params.first { $0.files != nil })
        #expect(mac.origin == "mac" && mac.concealed && mac.files == ["C:\\a.txt"] && mac.text?.length == 3)
        let host = try #require(params.first { $0.files == nil })
        #expect(host.origin == "host" && !host.concealed && host.text?.length == text.utf8.count)
        let writes = requests.all.filter { $0.method == "clipboard/write" }
        #expect(writes.map(\.data.count).reduce(0, +) == text.utf8.count + 3)
    }

    // MARK: - Pixels

    static func png(red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) throws -> Data {
        try image(type: "public.png", red: red, green: green, blue: blue, alpha: alpha)
    }

    static func image(type: String, red: UInt8, green: UInt8, blue: UInt8, alpha: UInt8) throws -> Data {
        let pixel = Data([red, green, blue, alpha])
        let provider = try #require(CGDataProvider(data: pixel as CFData))
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let image = try #require(
            CGImage(
                width: 1, height: 1, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: 4,
                space: sRGB,
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.last.rawValue), provider: provider, decode: nil,
                shouldInterpolate: false, intent: .defaultIntent))
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, type as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // The straight RGBA of a PNG's one pixel.
    static func rgba(of png: Data) throws -> [Int] {
        let source = try #require(CGImageSourceCreateWithData(png as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        var pixel = [UInt8](repeating: 0, count: 4)
        let sRGB = try #require(CGColorSpace(name: CGColorSpace.sRGB))
        let context = try #require(
            CGContext(
                data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                space: sRGB,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        let alpha = Int(pixel[3])
        return pixel.prefix(3).map { alpha == 0 ? 0 : (Int($0) * 255 + alpha / 2) / alpha } + [alpha]
    }

    @Test func convertsAPNGPixelToPremultipliedBGRA() throws {
        let (pixels, width, height) = try ClipboardPixels.bgra(
            fromPNG: try Self.png(red: 255, green: 0, blue: 0, alpha: 128))
        #expect((width, height) == (1, 1))
        #expect([UInt8](pixels) == [0, 0, 128, 128])

        let back = try Self.rgba(of: try ClipboardPixels.png(fromBGRA: pixels, width: 1, height: 1))
        #expect(zip(back, [255, 0, 0, 128]).allSatisfy { abs($0 - $1) <= 1 }, "\(back)")

        let transparent = try ClipboardPixels.bgra(fromPNG: try Self.png(red: 9, green: 9, blue: 9, alpha: 0))
        #expect([UInt8](transparent.pixels) == [0, 0, 0, 0])
    }

    // By ImageIO's allow list on macOS 27 and by the signature before it, which macOS 27 runs too (ADR-0221).
    @Test(arguments: ["public.tiff", "com.compuserve.gif", "public.jpeg"], [HostMacOS.floor, .everyFeature])
    func refusesAnImageThatIsNotAPNG(_ type: String, macOS: HostMacOS) throws {
        let image = try Self.image(type: type, red: 255, green: 0, blue: 0, alpha: 255)
        #expect(throws: ClipboardError.notAPNG) { try ClipboardPixels.bgra(fromPNG: image, macOS: macOS) }
        #expect(
            throws: ClipboardError.notAPNG,
            performing: { try ClipboardPixels.bgra(fromPNG: Data(PNGSignature.bytes) + Data(count: 64), macOS: macOS) })
        let png = try Self.png(red: 255, green: 0, blue: 0, alpha: 255)
        #expect(try ClipboardPixels.bgra(fromPNG: png, macOS: macOS).width == 1)
    }

    // The guest gets the image's pixels and a PNG encoded from them, which decodes to the same pixels.
    @Test func encodesThePNGForTheGuest() async throws {
        let requests = Requests()
        let agent = try ScriptedAgent { id, method, params, data in
            requests.record(method, params, data)
            return method == "clipboard/set"
                ? .send([ScriptedAgent.result(id, ["sequence": 2])])
                : .send([ScriptedAgent.result(id, [String: Any]())])
        }
        let client = try await agent.connect()
        let source = try Self.png(red: 0, green: 255, blue: 0, alpha: 255)

        _ = try await client.setClipboard(
            ClipboardContent(image: try ClipboardImage(png: source)), origin: .mac, concealed: false)

        let staged = requests.all.filter { $0.method == "clipboard/write" }.map(\.data).reduce(Data(), +)
        #expect([UInt8](staged.prefix(4)) == [0, 255, 0, 255])
        let png = staged.dropFirst(4)
        #expect(png.prefix(8) == Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]))
        #expect(try Self.rgba(of: Data(png)) == [0, 255, 0, 255])
        #expect(requests.all.last?.method == "clipboard/set")
        let set = try #require(try requests.sets().first)
        #expect(set.image == SetParams.Range(offset: 0, length: 4, width: 1, height: 1))
        #expect(set.png == SetParams.Range(offset: 4, length: png.count))
        #expect(set.text == nil && set.origin == "mac" && set.stage != nil)
    }
}
