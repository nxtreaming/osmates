import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Drives the adapter as a host's NCM driver does: descriptors, the class requests, then transfer blocks both ways.
@Suite struct USBNetworkAdapterTests {
    let sent = Sent()
    let adapter: USBNetworkAdapter
    static let mac = MACAddress("02:05:a7:de:00:01")!

    final class Sent: Sendable {
        let frames = Mutex<[Data]>([])
        let wakes = Mutex(0)
    }

    init() {
        let sent = sent
        adapter = USBNetworkAdapter(macAddress: Self.mac) { frames in sent.frames.withLock { $0 += frames } }
        adapter.connect { sent.wakes.withLock { $0 += 1 } }
    }

    // MARK: - Host

    func request(
        _ type: UInt8, _ request: UInt8, value: UInt16 = 0, index: UInt16 = 0, length: UInt16 = 0, data: [UInt8] = []
    )
        -> [UInt8]?
    {
        adapter.control(
            USBSetup(requestType: type, request: request, value: value, index: index, length: length), data: Data(data)
        ).map { [UInt8]($0) }
    }

    // Sets the configuration and selects the data interface's setting with the bulk endpoints.
    func bringUp() {
        #expect(request(0x00, 0x09, value: 1) != nil)
        #expect(request(0x01, 0x0B, value: 1, index: 1) != nil)
    }

    static func frame(_ size: Int, fill: UInt8) -> Data {
        Data([0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x02, 0x05, 0xA7, 0xDE, 0x00, 0x01, 0x08, 0x00])
            + Data(repeating: fill, count: size - 14)
    }

    static func word(_ bytes: [UInt8], _ offset: Int) -> Int {
        Int(bytes[offset]) | Int(bytes[offset + 1]) << 8
    }

    // MARK: - Tests

    @Test func describesOneNCMFunctionOfTwoInterfaces() throws {
        let device = try #require(request(0x80, 0x06, value: 0x0100, length: 18))
        #expect(Array(device[2..<8]) == [0x00, 0x02, 0xEF, 0x02, 0x01, 64], "interfaces associated by a descriptor")
        #expect(Array(device[8..<12]) == [0x09, 0x12, 0x04, 0x00])

        let configuration = try #require(request(0x80, 0x06, value: 0x0200, length: 255))
        #expect(configuration.count == 94)
        #expect(Array(configuration[2..<5]) == [94, 0, 2], "94 bytes, two interfaces")
        #expect(Array(configuration[9..<17]) == [8, 0x0B, 0, 2, 0x02, 0x0D, 0x00, 0], "the association")
        #expect(Array(configuration[17..<26]) == [9, 4, 0, 0, 1, 0x02, 0x0D, 0x00, 0], "communications, NCM")
        #expect(Array(configuration[26..<31]) == [5, 0x24, 0x00, 0x20, 0x01], "header, CDC 1.2")
        #expect(Array(configuration[31..<36]) == [5, 0x24, 0x06, 0, 1], "union of interfaces 0 and 1")
        #expect(Array(configuration[36..<49]) == [13, 0x24, 0x0F, 4, 0, 0, 0, 0, 0xEA, 0x05, 0, 0, 0], "1514 bytes")
        #expect(Array(configuration[49..<55]) == [6, 0x24, 0x1A, 0x00, 0x01, 0x01], "NCM 1.0, packet filter")
        #expect(Array(configuration[55..<62]) == [7, 5, 0x83, 3, 16, 0, 9], "notifications")
        #expect(Array(configuration[62..<71]) == [9, 4, 1, 0, 0, 0x0A, 0x00, 0x01, 0], "data, no endpoints")
        #expect(Array(configuration[71..<80]) == [9, 4, 1, 1, 2, 0x0A, 0x00, 0x01, 0], "data, transfer blocks")
        #expect(Array(configuration[80..<94]) == [7, 5, 0x81, 2, 0, 2, 0, 7, 5, 0x02, 2, 0, 2, 0])

        // The address as 12 hexadecimal digits in capitals.
        let address = try #require(request(0x80, 0x06, value: 0x0304, length: 255))
        #expect(address == [26, 3] + "0205A7DE0001".utf8.flatMap { [$0, 0] })
        #expect(request(0x80, 0x06, value: 0x0600, length: 255) == [10, 6, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 1, 0])
    }

    @Test func answersTheRequestsEveryNCMFunctionHas() throws {
        let parameters = try #require(request(0xA1, 0x80, length: 28))
        #expect(
            parameters == [28, 0, 1, 0, 0, 0x80, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0, 0, 0x80, 0, 0, 4, 0, 0, 0, 4, 0, 0, 0],
            "16-bit blocks of 32768 bytes, datagrams on 4-byte boundaries")
        #expect(request(0xA1, 0x85, length: 4) == [0, 0x80, 0, 0])
        #expect(request(0x21, 0x86, length: 4, data: [0, 0x40, 0, 0]) != nil)
        #expect(request(0xA1, 0x85, length: 4) == [0, 0x40, 0, 0])
        #expect(request(0x21, 0x86, length: 4, data: [0, 4, 0, 0]) == nil, "under 2048")
        #expect(request(0x21, 0x86, length: 4, data: [0, 0, 1, 0]) == nil, "over what the function has")
        #expect(request(0x21, 0x86, length: 8, data: [0, 0x40, 0, 0, 0, 0, 0, 0]) == nil, "no 8-byte form")
        #expect(request(0x21, 0x43, value: 0x000C) != nil, "directed and broadcast frames")
        #expect(request(0x21, 0x84, value: 1) == nil, "no 32-bit blocks to select")
        #expect(request(0x21, 0x40, value: 1, length: 6, data: [1, 0, 0x5E, 0, 0, 1]) == nil, "no multicast filters")
        // A new data interface setting starts from the function's defaults.
        #expect(request(0x00, 0x09, value: 1) != nil)
        #expect(request(0xA1, 0x85, length: 4) == [0, 0x80, 0, 0])
    }

    @Test func announcesItsLinkWhenTheDataInterfaceIsSelected() {
        #expect(request(0x00, 0x09, value: 1) != nil)
        #expect(request(0x81, 0x0A, index: 1, length: 1) == [0])
        #expect(adapter.transferIn(endpoint: 3, length: 16) == .pending)
        #expect(request(0x01, 0x0B, value: 1, index: 1) != nil)
        #expect(request(0x81, 0x0A, index: 1, length: 1) == [1])
        // The speed, 480 Mbit/s each way, before the connection.
        #expect(
            adapter.transferIn(endpoint: 3, length: 16)
                == .completed(Data([0xA1, 0x2A, 0, 0, 0, 0, 8, 0, 0, 0x38, 0x9C, 0x1C, 0, 0x38, 0x9C, 0x1C])))
        #expect(adapter.transferIn(endpoint: 3, length: 16) == .completed(Data([0xA1, 0x00, 1, 0, 0, 0, 0, 0])))
        #expect(adapter.transferIn(endpoint: 3, length: 16) == .pending)
    }

    @Test func packsReceivedFramesIntoTransferBlocks() throws {
        adapter.receive([Self.frame(60, fill: 1)])
        #expect(sent.wakes.withLock { $0 } == 0, "no frames before the host selects the data interface")
        bringUp()
        #expect(adapter.transferIn(endpoint: 1, length: 0x8000) == .pending)

        adapter.receive([Self.frame(61, fill: 1), Self.frame(1514, fill: 2), Data(count: 13)])
        #expect(sent.wakes.withLock { $0 } == 1)
        guard case .completed(let data) = adapter.transferIn(endpoint: 1, length: 0x8000) else {
            Issue.record("expected a transfer block")
            return
        }
        let block = [UInt8](data)
        // The header: its signature and length, the first sequence number, the block's length, the NDP after it.
        #expect(Array(block[..<6]) == [0x4E, 0x43, 0x4D, 0x48, 12, 0])
        #expect(Array(block[6..<12]) == [0, 0, 0x4C, 0x06, 12, 0], "1612 bytes")
        // The NDP: two datagrams, as a frame shorter than its header was dropped, and the entry that ends them.
        #expect(Array(block[12..<20]) == [0x4E, 0x43, 0x4D, 0x30, 20, 0, 0, 0])
        #expect(Array(block[20..<24]) == [32, 0, 61, 0])
        #expect(Array(block[24..<28]) == [96, 0, 0xEA, 0x05], "1514 bytes on the next 4-byte boundary")
        #expect(Array(block[28..<32]) == [0, 0, 0, 0])
        #expect(Data(block[32..<93]) == Self.frame(61, fill: 1))
        #expect(Array(block[93..<96]) == [0, 0, 0])
        #expect(Data(block[96..<1610]) == Self.frame(1514, fill: 2))
        #expect(block.count == 1612)

        // The host's own driver reads the block back to the same frames.
        #expect(USBNetworkAdapter.datagrams(in: data) == [Self.frame(61, fill: 1), Self.frame(1514, fill: 2)])
        adapter.receive([Self.frame(60, fill: 4)])
        guard case .completed(let next) = adapter.transferIn(endpoint: 1, length: 0x8000) else { return }
        #expect(Self.word([UInt8](next), 6) == 1, "the next sequence number")
    }

    @Test func fillsABlockOnlyAsFarAsTheHostReads() {
        bringUp()
        #expect(request(0x21, 0x86, length: 4, data: [0, 0x08, 0, 0]) != nil, "2048 bytes")
        adapter.receive([Self.frame(1010, fill: 1), Self.frame(1010, fill: 2), Self.frame(500, fill: 3)])
        var sizes: [Int] = []
        while case .completed(let block) = adapter.transferIn(endpoint: 1, length: 0x8000) {
            #expect(block.count <= 2048)
            sizes.append(USBNetworkAdapter.datagrams(in: block).count)
        }
        #expect(sizes == [1, 2], "two frames of 1010 bytes and their pointers pass 2048")
    }

    @Test func sendsTheFramesOfTheHostsBlocks() {
        #expect(adapter.transferOut(endpoint: 2, data: Data(count: 64)) == .pending, "no data interface yet")
        bringUp()
        var frames = [Self.frame(60, fill: 7), Self.frame(1514, fill: 8)]
        let block = USBNetworkAdapter.block(taking: &frames, limit: 0x8000, sequence: 9)
        #expect(frames.isEmpty)
        #expect(adapter.transferOut(endpoint: 2, data: block) == .completed(Data()))
        #expect(sent.frames.withLock { $0 } == [Self.frame(60, fill: 7), Self.frame(1514, fill: 8)])

        // A block whose NDP comes after its datagram, with a checksum the adapter drops, and no block length.
        var late = Array("NCMH".utf8) + [12, 0, 0, 0, 0, 0, 76, 0]
        late += [UInt8](Self.frame(60, fill: 9)) + [0xDE, 0xAD, 0xBE, 0xEF]
        late += Array("NCM1".utf8) + [16, 0, 0, 0, 12, 0, 64, 0, 0, 0, 0, 0]
        sent.frames.withLock { $0 = [] }
        #expect(adapter.transferOut(endpoint: 2, data: Data(late)) == .completed(Data()))
        #expect(sent.frames.withLock { $0 } == [Self.frame(60, fill: 9)])
    }

    @Test func sendsNothingOfABlockItCannotRead() {
        bringUp()
        var frames = [Self.frame(60, fill: 1)]
        let good = [UInt8](USBNetworkAdapter.block(taking: &frames, limit: 0x8000, sequence: 0))
        func broken(_ change: (inout [UInt8]) -> Void) -> Data {
            var block = good
            change(&block)
            return Data(block)
        }
        for block in [
            broken { $0[0] = 0x58 }, broken { $0[4] = 16 }, broken { $0[10] = 14 }, broken { $0[10] = 200 },
            broken { $0[12] = 0x58 }, broken { $0[16] = 6 }, broken { $0[20] = 4 }, broken { $0[22] = 13 },
            broken { $0[23] = 0x7F }, Data(good.prefix(11)), Data(),
        ] {
            #expect(USBNetworkAdapter.datagrams(in: block).isEmpty)
            #expect(adapter.transferOut(endpoint: 2, data: block) == .completed(Data()), "and the endpoint goes on")
        }
        #expect(sent.frames.withLock { $0.isEmpty })
        // An NDP that links to itself is read once.
        #expect(USBNetworkAdapter.datagrams(in: broken { $0[18] = 12 }).count == 1)
    }

    @Test func dropsWhatTheHostDoesNotReadAndStartsOverAtAReset() {
        bringUp()
        adapter.receive([Data](repeating: Self.frame(60, fill: 1), count: 2000))
        var count = 0
        while case .completed(let block) = adapter.transferIn(endpoint: 1, length: 0x8000) {
            count += USBNetworkAdapter.datagrams(in: block).count
        }
        #expect(count == USBNetworkAdapter.queueLimit)

        adapter.receive([Self.frame(60, fill: 1)])
        #expect(request(0x21, 0x43, value: 0) != nil, "a filter that passes nothing")
        adapter.receive([Self.frame(60, fill: 2)])
        #expect(request(0x01, 0x0B, value: 0, index: 1) != nil)
        #expect(adapter.transferIn(endpoint: 1, length: 0x8000) == .pending, "the first setting has no endpoints")
        #expect(request(0x01, 0x0B, value: 1, index: 1) != nil)
        #expect(adapter.transferIn(endpoint: 1, length: 0x8000) == .pending, "and flushed what waited")
        adapter.reset()
        #expect(adapter.transferIn(endpoint: 3, length: 16) == .pending, "not configured")
    }
}
