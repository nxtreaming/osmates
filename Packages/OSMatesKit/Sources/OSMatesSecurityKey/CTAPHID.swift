import Foundation
import OSMatesApplication
import Synchronization
import os

// What CTAPHID_CBOR carries to the authenticator: the command byte and its CBOR, and back the status byte and the
// response's CBOR. `waiting` says whether the key waits for the person, which the keepalives tell the platform.
public protocol CTAPCommandHandler: Sendable {
    func handle(_ request: Data, waiting: @escaping @Sendable (Bool) -> Void) async -> Data
}

// CTAPHID (CTAP 2.1, 11.2) over 64-byte HID reports: channels, transactions one at a time, packets in sequence,
// keepalives while a command runs, and CTAPHID_CANCEL. Everything runs on one queue, never on the caller's thread:
// the USB controller calls `receive` with its lock held, and a report sent back wakes the controller.
public final class CTAPHIDDevice: SecurityKeyLink, @unchecked Sendable {
    // `state` and `send` are confined to `queue`.
    public static let reportLength = 64
    // 64 - 7 + 128 × (64 - 5) (11.2.4).
    public static let largestMessage = 7609
    static let broadcast: UInt32 = 0xFFFF_FFFF
    // The CTAPHID protocol's version, and the device's own (11.2.9.1.3).
    static let protocolVersion: UInt8 = 2
    static let deviceVersion: [UInt8] = [1, 0, 0]
    // CAPABILITY_CBOR, and CAPABILITY_NMSG: no CTAP1/U2F.
    static let capabilities: UInt8 = 0x04 | 0x08
    // A message whose continuation packets stop coming is dropped (11.2.5.2).
    static let messageTimeout = Duration.seconds(3)
    // At least every 100 ms while a command runs (11.2.9.1.7).
    static let keepaliveInterval = Duration.milliseconds(100)
    // Channels a guest may hold; the oldest goes first.
    static let channelLimit = 64
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "security-key")

    enum Command: UInt8 {
        case ping = 0x01
        case message = 0x03
        case lock = 0x04
        case initialize = 0x06
        case wink = 0x08
        case cbor = 0x10
        case cancel = 0x11
        case keepalive = 0x3B
        case error = 0x3F
    }

    // 11.2.9.1.6.
    enum Failure: UInt8 {
        case invalidCommand = 0x01
        case invalidParameter = 0x02
        case invalidLength = 0x03
        case invalidSequence = 0x04
        case messageTimeout = 0x05
        case channelBusy = 0x06
        case invalidChannel = 0x0B
    }

    private struct Assembly {
        var channel: UInt32
        var command: UInt8
        var length: Int
        var data: Data
        var sequence: UInt8 = 0
        var serial: Int
    }

    private struct Running {
        var channel: UInt32
        var task: Task<Void, Never>?
        var waiting = false
        // INIT on the channel resynchronized it: the command's answer goes nowhere.
        var answers = true
        var serial: Int
    }

    private struct State {
        var channels: [UInt32] = []
        var nextChannel: UInt32
        var assembly: Assembly?
        var running: Running?
        var serial = 0
        var stopped = false
    }

    private let queue = DispatchQueue(label: "com.osmates.security-key.ctaphid")
    private let handler: any CTAPCommandHandler
    private let time: SecurityKeyTime
    private var state: State
    private var send: (@Sendable (Data) -> Void)?

    // `firstChannel` is where channel numbers start, random unless a test gives one.
    public init(handler: any CTAPCommandHandler, time: SecurityKeyTime = .continuous, firstChannel: UInt32? = nil) {
        self.handler = handler
        self.time = time
        state = State(nextChannel: firstChannel ?? UInt32.random(in: 1..<Self.broadcast))
    }

    public func connect(send: @escaping @Sendable (Data) -> Void) {
        queue.sync { self.send = send }
    }

    public func receive(_ report: Data) {
        let report = Data(report)
        queue.async { self.take(report) }
    }

    public func reset() {
        queue.async { self.dropTransactions(channels: true) }
    }

    public func stop() {
        queue.sync {
            state.stopped = true
            dropTransactions(channels: true)
            send = nil
        }
    }

    // Waits until the queue has handled what came before; for tests.
    func settle() {
        queue.sync {}
    }

    var isRunning: Bool {
        queue.sync { state.running != nil }
    }

    private func dropTransactions(channels: Bool) {
        state.assembly = nil
        state.running?.task?.cancel()
        state.running?.answers = false
        if channels {
            state.channels = []
        }
    }

    // MARK: - Packets (11.2.4)

    private func take(_ report: Data) {
        guard !state.stopped, report.count >= 5 else { return }
        var packet = [UInt8](report.prefix(Self.reportLength))
        packet += [UInt8](repeating: 0, count: Self.reportLength - packet.count)
        let channel = packet[0..<4].reduce(UInt32(0)) { $0 << 8 | UInt32($1) }
        if packet[4] & 0x80 != 0 {
            initialization(packet, channel: channel)
        } else {
            continuation(packet, channel: channel, sequence: packet[4])
        }
    }

    private func initialization(_ packet: [UInt8], channel: UInt32) {
        let command = packet[4] & 0x7F
        let length = Int(packet[5]) << 8 | Int(packet[6])
        if command == Command.initialize.rawValue {
            initialize(channel: channel, length: length, nonce: Array(packet[7..<15]))
            return
        }
        guard channel != 0, channel != Self.broadcast, state.channels.contains(channel) else {
            fail(.invalidChannel, on: channel)
            return
        }
        if command == Command.cancel.rawValue {
            // Never answered itself; the command it ends answers CTAP2_ERR_KEEPALIVE_CANCEL (11.2.9.1.5).
            if let running = state.running, running.channel == channel {
                running.task?.cancel()
            }
            return
        }
        if state.running != nil {
            fail(.channelBusy, on: channel)
            return
        }
        if let assembly = state.assembly {
            if assembly.channel == channel {
                state.assembly = nil
                fail(.invalidSequence, on: channel)
            } else {
                fail(.channelBusy, on: channel)
            }
            return
        }
        guard length <= Self.largestMessage else {
            fail(.invalidLength, on: channel)
            return
        }
        state.serial += 1
        let assembly = Assembly(
            channel: channel, command: command, length: length, data: Data(packet[7..<min(7 + length, 64)]),
            serial: state.serial)
        if assembly.data.count == length {
            dispatch(assembly)
            return
        }
        state.assembly = assembly
        expire(assembly.serial)
    }

    private func continuation(_ packet: [UInt8], channel: UInt32, sequence: UInt8) {
        // A continuation without its initialization, or of another channel, is ignored (11.2.5.4).
        guard var assembly = state.assembly, assembly.channel == channel else { return }
        guard sequence == assembly.sequence else {
            state.assembly = nil
            fail(.invalidSequence, on: channel)
            return
        }
        assembly.data.append(contentsOf: packet[5..<min(5 + assembly.length - assembly.data.count, 64)])
        assembly.sequence += 1
        if assembly.data.count == assembly.length {
            state.assembly = nil
            dispatch(assembly)
        } else if assembly.sequence > 0x7F {
            state.assembly = nil
            fail(.invalidSequence, on: channel)
        } else {
            state.assembly = assembly
        }
    }

    private func expire(_ serial: Int) {
        let time = time
        Task { [self] in
            try? await time.sleep(Self.messageTimeout)
            queue.async {
                guard let assembly = self.state.assembly, assembly.serial == serial else { return }
                self.state.assembly = nil
                self.fail(.messageTimeout, on: assembly.channel)
            }
        }
    }

    // MARK: - Commands (11.2.9)

    // On the broadcast channel it gives a new channel, at any time; on a channel of the guest's it drops that
    // channel's transaction (11.2.9.1.3, 11.2.5.3).
    private func initialize(channel: UInt32, length: Int, nonce: [UInt8]) {
        guard length == 8 else {
            fail(.invalidLength, on: channel)
            return
        }
        let given: UInt32
        if channel == Self.broadcast {
            given = allocate()
        } else if state.channels.contains(channel) {
            if state.assembly?.channel == channel {
                state.assembly = nil
            }
            if state.running?.channel == channel {
                state.running?.task?.cancel()
                state.running?.answers = false
            }
            given = channel
        } else {
            fail(.invalidChannel, on: channel)
            return
        }
        let reply =
            nonce + bigEndian(given) + [Self.protocolVersion] + Self.deviceVersion + [Self.capabilities]
        respond(Command.initialize.rawValue, Data(reply), on: channel)
    }

    private func allocate() -> UInt32 {
        var channel = state.nextChannel
        while channel == 0 || channel == Self.broadcast || state.channels.contains(channel) {
            channel &+= 1
        }
        state.nextChannel = channel &+ 1
        state.channels.append(channel)
        if state.channels.count > Self.channelLimit {
            state.channels.removeFirst()
        }
        return channel
    }

    private func dispatch(_ assembly: Assembly) {
        switch Command(rawValue: assembly.command) {
        case .ping:
            respond(assembly.command, assembly.data, on: assembly.channel)
        case .cbor:
            guard !assembly.data.isEmpty else {
                fail(.invalidLength, on: assembly.channel)
                return
            }
            run(assembly.data, on: assembly.channel, serial: assembly.serial)
        default:
            // CTAPHID_MSG (CAPABILITY_NMSG), WINK and LOCK, which are optional, KEEPALIVE and ERROR, which only a
            // device sends, and vendor commands.
            fail(.invalidCommand, on: assembly.channel)
        }
    }

    private func run(_ request: Data, on channel: UInt32, serial: Int) {
        let handler = handler
        state.running = Running(channel: channel, serial: serial)
        // The task holds the device until the command ends, which a stop's cancel hastens.
        let task = Task { [self] in
            let response = await handler.handle(request) { waiting in
                self.queue.async {
                    guard self.state.running?.serial == serial else { return }
                    self.state.running?.waiting = waiting
                    self.keepalive(serial)
                }
            }
            queue.async { self.finish(serial, response) }
        }
        state.running?.task = task
        keepAlive(serial)
    }

    private func finish(_ serial: Int, _ response: Data) {
        guard let running = state.running, running.serial == serial else { return }
        state.running = nil
        if running.answers {
            respond(Command.cbor.rawValue, response, on: running.channel)
        }
    }

    private func keepAlive(_ serial: Int) {
        let time = time
        Task { [self] in
            while true {
                do {
                    try await time.sleep(Self.keepaliveInterval)
                } catch {
                    return
                }
                let going = queue.sync {
                    guard state.running?.serial == serial else { return false }
                    keepalive(serial)
                    return true
                }
                if !going { return }
            }
        }
    }

    // STATUS_PROCESSING or STATUS_UPNEEDED.
    private func keepalive(_ serial: Int) {
        guard let running = state.running, running.serial == serial, running.answers else { return }
        respond(Command.keepalive.rawValue, Data([running.waiting ? 2 : 1]), on: running.channel)
    }

    private func fail(_ failure: Failure, on channel: UInt32) {
        respond(Command.error.rawValue, Data([failure.rawValue]), on: channel)
    }

    // The message as an initialization packet and as many continuation packets as it takes, each padded to 64.
    private func respond(_ command: UInt8, _ payload: Data, on channel: UInt32) {
        guard let send else { return }
        for packet in Self.packets(command, payload, on: channel) {
            send(packet)
        }
    }

    static func packets(_ command: UInt8, _ payload: Data, on channel: UInt32) -> [Data] {
        let payload = [UInt8](payload.prefix(largestMessage))
        var first = bigEndian(channel) + [0x80 | command, UInt8(payload.count >> 8), UInt8(payload.count & 0xFF)]
        first += payload.prefix(reportLength - 7)
        var packets = [padded(first)]
        var offset = reportLength - 7
        var sequence: UInt8 = 0
        while offset < payload.count {
            let end = min(offset + reportLength - 5, payload.count)
            packets.append(padded(bigEndian(channel) + [sequence] + payload[offset..<end]))
            offset = end
            sequence += 1
        }
        return packets
    }

    private static func padded(_ bytes: [UInt8]) -> Data {
        Data(bytes + [UInt8](repeating: 0, count: reportLength - bytes.count))
    }
}

private func bigEndian(_ value: UInt32) -> [UInt8] {
    [UInt8(value >> 24), UInt8(value >> 16 & 0xFF), UInt8(value >> 8 & 0xFF), UInt8(value & 0xFF)]
}
