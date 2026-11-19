import Foundation

// "OSMates Audio", a UAC2 function shaped as Linux's gadget: a fixed clock per direction, speaker on interface 1 and
// microphone on 2 (ADR-0099). @unchecked Sendable: `lock` guards `standard`.
final class USBAudioDevice: USBIsochronousDevice, USBBuiltInDevice, @unchecked Sendable {
    static let rate: UInt32 = 48_000
    // Endpoints, by address, and their packets: 49 frames at most, one frame above nominal, as Windows asks.
    static let speaker: UInt8 = 0x01
    static let feedback: UInt8 = 0x81
    static let microphone: UInt8 = 0x82
    static let speakerPacket = 196
    static let feedbackPacket = 4
    static let microphonePacket = 98
    // bInterval 4 at high speed: 2^3 microframes, 1 ms.
    static let interval = 8
    private static let clocks: Set<UInt8> = [1, 2]
    private static let endpoints: Set<UInt8> = [speaker, feedback, microphone]

    let speed = USBSpeed.high
    private let sound: MachineSound
    private let lock = NSLock()
    private var standard = USBAudioDevice.requests

    init(sound: MachineSound) {
        self.sound = sound
    }

    struct SavedState: Codable, Equatable, Sendable {
        var standard: USBStandardRequests.SavedState
    }

    func capture() throws -> DeviceState {
        .audio(SavedState(standard: lock.withLock { standard.saved }))
    }

    func restore(_ state: DeviceState) throws {
        guard case .audio(let saved) = state else { throw DeviceState.mismatch("the USB audio device", state) }
        var restored = Self.requests
        try restored.restore(saved.standard, endpoints: Self.endpoints, device: "the USB audio device")
        lock.withLock { standard = restored }
    }

    func connect(wake: @escaping @Sendable () -> Void) {}

    func reset() {
        let streamed = lock.withLock {
            defer { standard = Self.requests }
            return records
        }
        if streamed { sound.microphoneStreamEnded() }
    }

    // Under `lock`: the microphone's alternate with its endpoint is selected.
    private var records: Bool {
        standard.configuration == 1 && standard.alternates[2] == 1
    }

    // No more than the setup's wLength, as the other devices answer.
    func control(_ setup: USBSetup, data: Data) -> Data? {
        handle(setup).map { setup.isIn ? Data($0.prefix(Int(setup.length))) : Data() }
    }

    private func handle(_ setup: USBSetup) -> Data? {
        let (answer, ended) = lock.withLock {
            let streamed = records
            let answer = standard.handle(setup, endpoints: Self.endpoints)
            return (answer, streamed && !records)
        }
        if ended { sound.microphoneStreamEnded() }
        switch answer {
        case .data(let reply): return reply
        case .stall: return nil
        case .unhandled: break
        }
        if (setup.requestType, setup.request) == (0x80, 0x06) {
            return Self.descriptor(type: UInt8(setup.value >> 8), index: UInt8(setup.value & 0xFF)).map { Data($0) }
        }
        return Self.classRequest(setup)
    }

    // UAC2 5.2: the clocks' sampling frequency, CUR and RANGE, to interface 0; anything else stalls, a SET CUR too,
    // as the clocks are fixed.
    static func classRequest(_ setup: USBSetup) -> Data? {
        let entity = UInt8(setup.index >> 8)
        let interface = UInt8(setup.index & 0xFF)
        let control = UInt8(setup.value >> 8)
        guard setup.requestType == 0xA1, interface == 0, clocks.contains(entity), control == 0x01,
            setup.value & 0xFF == 0
        else { return nil }
        let reply: [UInt8]
        switch setup.request {
        case 0x01: reply = USBDescriptor.le32(rate)
        case 0x02:
            reply = USBDescriptor.le(1) + USBDescriptor.le32(rate) + USBDescriptor.le32(rate) + USBDescriptor.le32(0)
        default: return nil
        }
        return Data(reply.prefix(Int(setup.length)))
    }

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        .stalled
    }

    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        .stalled
    }

    // MARK: - Isochronous

    func isochronousEndpoints() -> [UInt8: USBIsochronousEndpoint] {
        let (configuration, alternates) = lock.withLock { (standard.configuration, standard.alternates) }
        guard configuration == 1 else { return [:] }
        var endpoints: [UInt8: USBIsochronousEndpoint] = [:]
        if alternates[1] == 1 {
            endpoints[Self.speaker] = USBIsochronousEndpoint(interval: Self.interval, packetSize: Self.speakerPacket)
            endpoints[Self.feedback] = USBIsochronousEndpoint(interval: Self.interval, packetSize: Self.feedbackPacket)
        }
        if alternates[2] == 1 {
            endpoints[Self.microphone] = USBIsochronousEndpoint(
                interval: Self.interval, packetSize: Self.microphonePacket)
        }
        return endpoints
    }

    func prepare() {
        sound.prepare()
    }

    func isochronousOut(endpoint: UInt8, data: Data) -> USBIsochronousResult {
        if endpoint == Self.speaker {
            sound.play(data)
        }
        return .moved(Data())
    }

    func isochronousIn(endpoint: UInt8, maximum: Int) -> USBIsochronousResult {
        switch endpoint {
        case Self.feedback: .moved(Data(USBDescriptor.le32(sound.feedbackValue()).prefix(maximum)))
        case Self.microphone: .moved(sound.record(maximum: maximum))
        default: .moved(Data())
        }
    }

    func missedService(endpoint: UInt8, count: Int) {
        sound.missedService(count: count)
    }

    // MARK: - Descriptors (USB 2.0 9.6, UAC2 4)

    static func descriptor(type: UInt8, index: UInt8) -> [UInt8]? {
        switch type {
        case 1: deviceDescriptor
        case 2 where index == 0: configuration(type: 2, highSpeed: true)
        case 3:
            USBDescriptor.string(index, of: [USBDescriptor.manufacturer, DeviceIdentifiers.audioProduct, "1"]).map {
                [UInt8]($0)
            }
        case 6: [10, 6] + USBDescriptor.le(0x0200) + [0xEF, 0x02, 0x01, 64, 1, 0]
        case 7 where index == 0: configuration(type: 7, highSpeed: false)
        default: nil
        }
    }

    // A composite device whose function an IAD describes: class EF/02/01.
    static let deviceDescriptor: [UInt8] =
        [18, 1] + USBDescriptor.le(0x0200) + [0xEF, 0x02, 0x01, 64]
        + USBDescriptor.le(DeviceIdentifiers.audio.vendor) + USBDescriptor.le(DeviceIdentifiers.audio.product)
        + USBDescriptor.le(0x0100) + [1, 2, 3, 1]

    // The configuration at high speed, or at full speed as the other-speed configuration: there 1 ms frames and a
    // 10.14 feedback of 3 bytes.
    static func configuration(type: UInt8, highSpeed: Bool) -> [UInt8] {
        let interval: UInt8 = highSpeed ? 4 : 1
        let feedbackSize = UInt16(highSpeed ? feedbackPacket : 3)
        let association: [UInt8] = [8, 0x0B, 0, 3, 0x01, 0x00, 0x20, 2]
        let control: [UInt8] = [9, 4, 0, 0, 0, 0x01, 0x01, 0x20, 0]
        // Internal fixed clock, its frequency read-only.
        func clock(_ id: UInt8) -> [UInt8] { [8, 0x24, 0x0A, id, 0x01, 0x01, 0, 0] }
        func inputTerminal(_ id: UInt8, type: UInt16, clock: UInt8, channels: UInt8, map: UInt32) -> [UInt8] {
            [17, 0x24, 0x02, id] + USBDescriptor.le(type) + [0, clock, channels] + USBDescriptor.le32(map) + [0]
                + USBDescriptor.le(0) + [0]
        }
        func outputTerminal(_ id: UInt8, type: UInt16, source: UInt8, clock: UInt8) -> [UInt8] {
            [12, 0x24, 0x03, id] + USBDescriptor.le(type) + [0, source, clock] + USBDescriptor.le(0) + [0]
        }
        let entities =
            clock(1) + clock(2) + inputTerminal(3, type: 0x0101, clock: 1, channels: 2, map: 0x3)
            + outputTerminal(4, type: 0x0301, source: 3, clock: 1)
            + inputTerminal(5, type: 0x0201, clock: 2, channels: 1, map: 0x4)
            + outputTerminal(6, type: 0x0101, source: 5, clock: 2)
        // The I/O box category, bcdADC 2.0.
        let header =
            [9, 0x24, 0x01] + USBDescriptor.le(0x0200) + [0x08] + USBDescriptor.le(UInt16(9 + entities.count)) + [0]
        func streaming(_ number: UInt8, link: UInt8, channels: UInt8, map: UInt32, endpoints: [[UInt8]]) -> [UInt8] {
            [9, 4, number, 0, 0, 0x01, 0x02, 0x20, 0] + [9, 4, number, 1, UInt8(endpoints.count), 0x01, 0x02, 0x20, 0]
                + [16, 0x24, 0x01, link, 0, 0x01] + USBDescriptor.le32(1) + [channels] + USBDescriptor.le32(map) + [0]
                + [6, 0x24, 0x02, 0x01, 2, 16] + endpoints.flatMap(\.self)
        }
        let classEndpoint: [UInt8] = [8, 0x25, 0x01, 0, 0, 0, 0, 0]
        let speakerEndpoint =
            [7, 5, speaker, 0x05] + USBDescriptor.le(UInt16(speakerPacket)) + [interval] + classEndpoint
        let feedbackEndpoint = [7, 5, feedback, 0x11] + USBDescriptor.le(feedbackSize) + [interval]
        let microphoneEndpoint =
            [7, 5, microphone, 0x05] + USBDescriptor.le(UInt16(microphonePacket)) + [interval] + classEndpoint
        let body =
            association + control + header + entities
            + streaming(1, link: 3, channels: 2, map: 0x3, endpoints: [speakerEndpoint, feedbackEndpoint])
            + streaming(2, link: 6, channels: 1, map: 0x4, endpoints: [microphoneEndpoint])
        // Bus-powered, 100 mA.
        return [9, type] + USBDescriptor.le(UInt16(9 + body.count)) + [3, 1, 0, 0x80, 50] + body
    }

    // AudioControl has one alternate setting, each stream two.
    private static var requests: USBStandardRequests {
        USBStandardRequests(alternateCounts: [1, 2, 2])
    }
}
