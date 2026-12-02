import Foundation
import OSMatesExpectations
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesSecurityKey

// A handler that echoes a CBOR request at once, or waits for the person until the test answers or the platform
// cancels.
final class FakeCommandHandler: CTAPCommandHandler, Sendable {
    private let state = Mutex<(waits: Bool, waiting: CheckedContinuation<Data, Never>?, requests: [Data])>(
        (false, nil, []))

    init(waits: Bool = false) {
        state.withLock { $0.waits = waits }
    }

    var requests: [Data] { state.withLock { $0.requests } }
    var isWaiting: Bool { state.withLock { $0.waiting != nil } }

    func answer(_ response: Data) {
        state.withLock { state in
            defer { state.waiting = nil }
            return state.waiting
        }?.resume(returning: response)
    }

    func handle(_ request: Data, waiting: @escaping @Sendable (Bool) -> Void) async -> Data {
        let waits = state.withLock { state in
            state.requests.append(request)
            return state.waits
        }
        guard waits else { return Data([0]) + request }
        waiting(true)
        defer { waiting(false) }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let cancelled = state.withLock { state in
                    if Task.isCancelled { return true }
                    state.waiting = continuation
                    return false
                }
                if cancelled { continuation.resume(returning: Data([CTAPStatus.keepaliveCancel.rawValue])) }
            }
        } onCancel: {
            answer(Data([CTAPStatus.keepaliveCancel.rawValue]))
        }
    }
}

// The reports a guest's platform writes and the ones the key sends back (CTAP 2.1, 11.2.4).
final class Reports: Sendable {
    let sent = Mutex<[Data]>([])

    var all: [Data] { sent.withLock { $0 } }

    func take() -> [Data] {
        sent.withLock { reports in
            defer { reports = [] }
            return reports
        }
    }

    func wait(for count: Int) async throws -> [Data] {
        for _ in 0..<2000 {
            if sent.withLock({ $0.count >= count }) { return take() }
            try await Task.sleep(for: .milliseconds(2))
        }
        Issue.record("\(count) reports did not come; \(all.count) did")
        return take()
    }

    static func initialization(_ channel: UInt32, _ command: UInt8, _ payload: [UInt8], length: Int? = nil) -> Data {
        let count = length ?? payload.count
        var bytes = channelBytes(channel) + [0x80 | command, UInt8(count >> 8), UInt8(count & 0xFF)] + payload
        bytes = Array(bytes.prefix(64))
        return Data(bytes + [UInt8](repeating: 0, count: 64 - bytes.count))
    }

    static func continuation(_ channel: UInt32, _ sequence: UInt8, _ payload: [UInt8]) -> Data {
        let bytes = channelBytes(channel) + [sequence] + payload.prefix(59)
        return Data(bytes + [UInt8](repeating: 0, count: 64 - bytes.count))
    }

    static func channelBytes(_ channel: UInt32) -> [UInt8] {
        [UInt8(channel >> 24), UInt8(channel >> 16 & 0xFF), UInt8(channel >> 8 & 0xFF), UInt8(channel & 0xFF)]
    }

    // A message from its packets.
    static func message(_ packets: [Data]) -> (channel: UInt32, command: UInt8, payload: [UInt8]) {
        let first = [UInt8](packets[0])
        let channel = first[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        let length = Int(first[5]) << 8 | Int(first[6])
        var payload = Array(first[7...])
        for packet in packets.dropFirst() {
            payload += [UInt8](packet)[5...]
        }
        return (channel, first[4] & 0x7F, Array(payload.prefix(length)))
    }
}

@Suite(.timeLimit(.minutes(1))) struct CTAPHIDTests {
    static let first: UInt32 = 0x0102_0304
    static let broadcast: UInt32 = 0xFFFF_FFFF
    static let nonce: [UInt8] = [1, 2, 3, 4, 5, 6, 7, 8]

    let clock = ManualClock()
    let reports = Reports()

    func device(_ handler: FakeCommandHandler = FakeCommandHandler()) -> CTAPHIDDevice {
        let clock = clock
        let device = CTAPHIDDevice(
            handler: handler,
            time: SecurityKeyTime(now: { clock.now.offset }, sleep: { try await clock.sleep(for: $0) }),
            firstChannel: Self.first)
        device.connect { [reports] report in reports.sent.withLock { $0.append(report) } }
        return device
    }

    // CTAPHID_INIT on the broadcast channel: the nonce, the new channel, protocol 2, CBOR and no MSG (11.2.9.1.3).
    func open(_ device: CTAPHIDDevice) async throws -> UInt32 {
        device.receive(Reports.initialization(Self.broadcast, 0x06, Self.nonce))
        let reply = Reports.message(try await reports.wait(for: 1))
        #expect(reply.channel == Self.broadcast && reply.command == 0x06)
        #expect(Array(reply.payload[0..<8]) == Self.nonce)
        #expect(reply.payload[12] == 2)
        #expect(reply.payload[16] == 0x0C)
        return reply.payload[8..<12].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
    }

    @Test func givesChannelsOnTheBroadcastChannel() async throws {
        let device = device()
        #expect(try await open(device) == Self.first)
        #expect(try await open(device) == Self.first + 1)
        // INIT on a channel it gave synchronizes it and answers there.
        device.receive(Reports.initialization(Self.first, 0x06, Self.nonce))
        let reply = Reports.message(try await reports.wait(for: 1))
        #expect(reply.channel == Self.first && reply.payload[8..<12] == [1, 2, 3, 4])
    }

    // A message longer than one packet comes back in packets of the same channel, in sequence (11.2.4).
    @Test func echoesAPingAcrossPackets() async throws {
        let device = device()
        let channel = try await open(device)
        let payload = (0..<200).map { UInt8($0 & 0xFF) }
        device.receive(Reports.initialization(channel, 0x01, Array(payload[0..<57]), length: payload.count))
        device.receive(Reports.continuation(channel, 0, Array(payload[57..<116])))
        device.receive(Reports.continuation(channel, 1, Array(payload[116..<175])))
        device.receive(Reports.continuation(channel, 2, Array(payload[175...])))
        let packets = try await reports.wait(for: 4)
        #expect(packets.allSatisfy { $0.count == 64 })
        #expect(packets.dropFirst().enumerated().allSatisfy { $0.element[4] == UInt8($0.offset) })
        let reply = Reports.message(packets)
        #expect(reply.command == 0x01 && reply.payload == payload)
    }

    static let failures: [(String, UInt8)] = [
        ("unknownChannel", 0x0B), ("zeroChannel", 0x0B), ("broadcastCommand", 0x0B), ("message", 0x01),
        ("wink", 0x01), ("lock", 0x01), ("vendor", 0x01), ("tooLong", 0x03), ("emptyCBOR", 0x03),
        ("initLength", 0x03), ("sequence", 0x04),
    ]

    @Test(arguments: failures.map(\.0)) func answersErrorsOnTheChannel(_ name: String) async throws {
        let device = device()
        let channel = try await open(device)
        let expected = try #require(Self.failures.first { $0.0 == name }?.1)
        var on = channel
        switch name {
        case "unknownChannel":
            on = 0x0BAD_0BAD
            device.receive(Reports.initialization(on, 0x01, [1]))
        case "zeroChannel":
            on = 0
            device.receive(Reports.initialization(on, 0x01, [1]))
        case "broadcastCommand":
            on = Self.broadcast
            device.receive(Reports.initialization(on, 0x10, [4]))
        case "message": device.receive(Reports.initialization(channel, 0x03, [0, 1, 0, 0]))
        case "wink": device.receive(Reports.initialization(channel, 0x08, []))
        case "lock": device.receive(Reports.initialization(channel, 0x04, [1]))
        case "vendor": device.receive(Reports.initialization(channel, 0x40, []))
        case "tooLong": device.receive(Reports.initialization(channel, 0x01, [], length: 7610))
        case "emptyCBOR": device.receive(Reports.initialization(channel, 0x10, []))
        case "initLength": device.receive(Reports.initialization(channel, 0x06, [1, 2, 3, 4]))
        case "sequence":
            device.receive(Reports.initialization(channel, 0x01, Array(repeating: 1, count: 57), length: 100))
            device.receive(Reports.continuation(channel, 1, []))
        default: Issue.record("no case named \(name)")
        }
        let reply = Reports.message(try await reports.wait(for: 1))
        #expect(reply.channel == on && reply.command == 0x3F && reply.payload == [expected])
    }

    // Transactions one at a time: another channel waits, and a continuation without its start is ignored
    // (11.2.5.1, 11.2.5.4).
    @Test func takesOneTransactionAtATime() async throws {
        let device = device()
        let one = try await open(device)
        let two = try await open(device)
        device.receive(Reports.continuation(two, 0, [1, 2, 3]))
        device.receive(Reports.initialization(one, 0x01, Array(repeating: 1, count: 57), length: 100))
        device.receive(Reports.initialization(two, 0x01, [9]))
        let busy = Reports.message(try await reports.wait(for: 1))
        #expect(busy.channel == two && busy.command == 0x3F && busy.payload == [0x06])
        device.receive(Reports.continuation(one, 0, Array(repeating: 1, count: 43)))
        let reply = Reports.message(try await reports.wait(for: 2))
        #expect(reply.channel == one && reply.payload == Array(repeating: 1, count: 100))
    }

    // A message whose next packet never comes is dropped with ERR_MSG_TIMEOUT (11.2.5.2).
    @Test func dropsAMessageThatStops() async throws {
        let device = device()
        let channel = try await open(device)
        device.receive(Reports.initialization(channel, 0x01, Array(repeating: 1, count: 57), length: 100))
        try await waitForSleepers(1)
        clock.advance(by: CTAPHIDDevice.messageTimeout)
        let reply = Reports.message(try await reports.wait(for: 1))
        #expect(reply.channel == channel && reply.command == 0x3F && reply.payload == [0x05])
        device.receive(Reports.initialization(channel, 0x01, [7]))
        #expect(Reports.message(try await reports.wait(for: 1)).payload == [7])
    }

    // While the person is asked, KEEPALIVE says STATUS_UPNEEDED every 100 ms, and the answer ends the transaction
    // (11.2.9.1.7).
    @Test func keepsThePlatformWaitingForThePerson() async throws {
        let handler = FakeCommandHandler(waits: true)
        let device = device(handler)
        let channel = try await open(device)
        device.receive(Reports.initialization(channel, 0x10, [0x0B]))
        try await eventually(timeout: .seconds(4), every: .milliseconds(2)) { handler.isWaiting }
        let status = Reports.message(try await reports.wait(for: 1))
        #expect(status.command == 0x3B && status.payload == [2])
        try await waitForSleepers(1)
        clock.advance(by: CTAPHIDDevice.keepaliveInterval)
        #expect(Reports.message(try await reports.wait(for: 1)).payload == [2])
        // Another channel is busy meanwhile.
        let other = try await open(device)
        device.receive(Reports.initialization(other, 0x10, [0x04]))
        #expect(Reports.message(try await reports.wait(for: 1)).payload == [0x06])
        handler.answer(Data([0]))
        let reply = Reports.message(try await reports.wait(for: 2).filter { $0[4] == 0x90 })
        #expect(reply.channel == channel && reply.payload == [0])
    }

    // CTAPHID_CANCEL ends the request, which answers CTAP2_ERR_KEEPALIVE_CANCEL itself (11.2.9.1.5).
    @Test func cancelsWhatWaits() async throws {
        let handler = FakeCommandHandler(waits: true)
        let device = device(handler)
        let channel = try await open(device)
        device.receive(Reports.initialization(channel, 0x10, [0x0B]))
        try await eventually(timeout: .seconds(4), every: .milliseconds(2)) { handler.isWaiting }
        _ = try await reports.wait(for: 1)
        device.receive(Reports.initialization(channel, 0x11, []))
        let reply = try await reports.wait(for: 2).filter { $0[4] == 0x90 }
        #expect(Reports.message(reply).payload == [0x2D])
    }

    // INIT on the channel abandons its transaction, whose answer then goes nowhere (11.2.5.3).
    @Test func resynchronizesAChannel() async throws {
        let handler = FakeCommandHandler(waits: true)
        let device = device(handler)
        let channel = try await open(device)
        device.receive(Reports.initialization(channel, 0x10, [0x0B]))
        try await eventually(timeout: .seconds(4), every: .milliseconds(2)) { handler.isWaiting }
        _ = try await reports.wait(for: 1)
        device.receive(Reports.initialization(channel, 0x06, Self.nonce))
        #expect(Reports.message(try await reports.wait(for: 1)).command == 0x06)
        try await eventually(timeout: .seconds(4), every: .milliseconds(2)) { !device.isRunning }
        device.receive(Reports.initialization(channel, 0x01, [5]))
        let reply = Reports.message(try await reports.wait(for: 1))
        #expect(reply.command == 0x01 && reply.payload == [5])
        #expect(reports.all.isEmpty)
    }

    // A bus reset forgets the channels.
    @Test func forgetsChannelsAtAReset() async throws {
        let device = device()
        let channel = try await open(device)
        device.reset()
        device.receive(Reports.initialization(channel, 0x01, [1]))
        #expect(Reports.message(try await reports.wait(for: 1)).payload == [0x0B])
        device.stop()
        device.receive(Reports.initialization(Self.broadcast, 0x06, Self.nonce))
        device.settle()
        #expect(reports.all.isEmpty)
    }

    func waitForSleepers(_ count: Int) async throws {
        let clock = clock
        try await eventually(timeout: .seconds(4), every: .milliseconds(2)) { clock.sleepers >= count }
    }
}
