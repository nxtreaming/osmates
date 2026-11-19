import Foundation
import Testing

@testable import OSMatesHypervisor

@Suite struct USBAudioDeviceTests {
    let device = USBAudioDevice(
        sound: MachineSound(settings: .quiet, host: nil, report: { _ in }, perform: { $0() }))

    func get(_ type: UInt8, index: UInt8 = 0, length: UInt16 = 512) -> [UInt8]? {
        device.control(
            USBSetup(requestType: 0x80, request: 0x06, value: UInt16(type) << 8 | UInt16(index), length: length),
            data: Data()
        ).map { [UInt8]($0) }
    }

    func request(_ type: UInt8, _ request: UInt8, value: UInt16 = 0, index: UInt16 = 0, length: UInt16 = 0) -> Data? {
        device.control(
            USBSetup(requestType: type, request: request, value: value, index: index, length: length), data: Data())
    }

    // Linux's UAC2 gadget's shape: one function, one fixed clock for each direction, 226 bytes at high speed.
    @Test func describesItselfAsUAC2() throws {
        #expect(
            get(1) == [
                18, 1, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 0x09, 0x12, 0x04, 0x00, 0x00, 0x01, 1, 2, 3, 1,
            ])
        let streamingSpeaker: [UInt8] =
            [9, 4, 1, 0, 0, 1, 2, 0x20, 0, 9, 4, 1, 1, 2, 1, 2, 0x20, 0]
            + [16, 0x24, 1, 3, 0, 1, 1, 0, 0, 0, 2, 3, 0, 0, 0, 0] + [6, 0x24, 2, 1, 2, 16]
            + [7, 5, 0x01, 0x05, 196, 0, 4] + [8, 0x25, 1, 0, 0, 0, 0, 0] + [7, 5, 0x81, 0x11, 4, 0, 4]
        let streamingMicrophone: [UInt8] =
            [9, 4, 2, 0, 0, 1, 2, 0x20, 0, 9, 4, 2, 1, 1, 1, 2, 0x20, 0]
            + [16, 0x24, 1, 6, 0, 1, 1, 0, 0, 0, 1, 4, 0, 0, 0, 0] + [6, 0x24, 2, 1, 2, 16]
            + [7, 5, 0x82, 0x05, 98, 0, 4] + [8, 0x25, 1, 0, 0, 0, 0, 0]
        let control: [UInt8] =
            [9, 4, 0, 0, 0, 1, 1, 0x20, 0] + [9, 0x24, 1, 0x00, 0x02, 0x08, 83, 0, 0]
            + [8, 0x24, 0x0A, 1, 1, 1, 0, 0] + [8, 0x24, 0x0A, 2, 1, 1, 0, 0]
            + [17, 0x24, 2, 3, 0x01, 0x01, 0, 1, 2, 3, 0, 0, 0, 0, 0, 0, 0]
            + [12, 0x24, 3, 4, 0x01, 0x03, 0, 3, 1, 0, 0, 0]
            + [17, 0x24, 2, 5, 0x01, 0x02, 0, 2, 1, 4, 0, 0, 0, 0, 0, 0, 0]
            + [12, 0x24, 3, 6, 0x01, 0x01, 0, 5, 2, 0, 0, 0]
        let configuration: [UInt8] =
            [9, 2, 226, 0, 3, 1, 0, 0x80, 50] + [8, 0x0B, 0, 3, 1, 0, 0x20, 2] + control + streamingSpeaker
            + streamingMicrophone
        #expect(configuration.count == 226)
        #expect(get(2) == configuration)
        #expect(get(2, length: 9) == Array(configuration.prefix(9)))
        #expect(get(6) == [10, 6, 0x00, 0x02, 0xEF, 0x02, 0x01, 64, 1, 0])
        // At full speed: 1 ms frames and a 10.14 feedback of 3 bytes.
        let other = try #require(get(7))
        #expect(other[1] == 7 && other.count == 226)
        #expect(Self.contains(other, [7, 5, 0x81, 0x11, 3, 0, 1]))
        #expect(Self.contains(other, [7, 5, 0x01, 0x05, 196, 0, 1]))
        #expect(get(3, index: 2) == [28, 3] + "OSMates Audio".utf16.flatMap { [UInt8($0), 0] })
        #expect(get(3, index: 3) == [4, 3, 0x31, 0])
    }

    @Test func answersItsClocks() {
        for clock: UInt16 in [1, 2] {
            #expect(request(0xA1, 0x01, value: 0x0100, index: clock << 8, length: 4) == Data([0x80, 0xBB, 0, 0]))
            #expect(request(0xA1, 0x02, value: 0x0100, index: clock << 8, length: 2) == Data([1, 0]))
            #expect(
                request(0xA1, 0x02, value: 0x0100, index: clock << 8, length: 14)
                    == Data([1, 0, 0x80, 0xBB, 0, 0, 0x80, 0xBB, 0, 0, 0, 0, 0, 0]))
            // The clock is fixed, and its validity is not declared.
            #expect(request(0x21, 0x01, value: 0x0100, index: clock << 8, length: 4) == nil)
            #expect(request(0xA1, 0x01, value: 0x0200, index: clock << 8, length: 1) == nil)
        }
        #expect(request(0xA1, 0x01, value: 0x0100, index: 3 << 8, length: 4) == nil, "a terminal")
        #expect(request(0xA1, 0x01, value: 0x0100, index: 9 << 8, length: 4) == nil, "no such entity")
    }

    // GET_STATUS, GET_CONFIGURATION and GET_INTERFACE with a wLength shorter than their reply: no more than asked, as
    // the fuzz target's `crash-557488764e2c` found.
    @Test func cutsEveryReplyToItsLength() {
        #expect(request(0x80, 0x00, length: 1) == Data([0]))
        #expect(request(0x82, 0x00, index: 0x81, length: 0) == Data())
        #expect(request(0x80, 0x08, length: 0) == Data())
        #expect(request(0x00, 0x09, value: 1) == Data())
        #expect(request(0x81, 0x0A, index: 1, length: 0) == Data())
        #expect(request(0xA1, 0x01, value: 0x0100, index: 0x0100, length: 2) == Data([0x80, 0xBB]))
    }

    @Test func selectsStreamsByAlternateSetting() {
        #expect(request(0x00, 0x09, value: 1) != nil)
        #expect(request(0x01, 0x0B, value: 1, index: 1) != nil)
        #expect(Set(device.isochronousEndpoints().keys) == [0x01, 0x81])
        #expect(request(0x01, 0x0B, value: 1, index: 2) != nil)
        #expect(Set(device.isochronousEndpoints().keys) == [0x01, 0x81, 0x82])
        #expect(request(0x81, 0x0A, index: 2, length: 1) == Data([1]))
        #expect(request(0x01, 0x0B, value: 0, index: 1) != nil)
        #expect(Set(device.isochronousEndpoints().keys) == [0x82])
        #expect(request(0x01, 0x0B, value: 2, index: 2) == nil)
        #expect(request(0x01, 0x0B, value: 1, index: 0) == nil, "AudioControl has one alternate")
        #expect(request(0x00, 0x09, value: 1) != nil)
        #expect(device.isochronousEndpoints().isEmpty)
        #expect(request(0x01, 0x0B, value: 1, index: 1) != nil)
        device.reset()
        #expect(device.isochronousEndpoints().isEmpty)
    }

    // Alternate 0 on the microphone's interface, or a reset, ends its stream, which takes what the stream counted.
    @Test func endsTheMicrophonesStreamAtItsAlternateZero() {
        let sound = MachineSound(settings: .quiet, host: nil, report: { _ in }, perform: { $0() })
        let device = USBAudioDevice(sound: sound)
        func request(_ type: UInt8, _ request: UInt8, value: UInt16 = 0, index: UInt16 = 0) {
            _ = device.control(
                USBSetup(requestType: type, request: request, value: value, index: index, length: 0), data: Data())
        }
        request(0x00, 0x09, value: 1)
        request(0x01, 0x0B, value: 1, index: 2)
        _ = device.isochronousIn(endpoint: 0x82, maximum: 98)
        request(0x01, 0x0B, value: 1, index: 1)
        #expect(sound.microphoneStreamEnded().frames == 48, "the speaker's alternate leaves the stream on")
        _ = device.isochronousIn(endpoint: 0x82, maximum: 98)
        request(0x01, 0x0B, value: 0, index: 2)
        #expect(sound.microphoneStreamEnded().frames == 0, "alternate 0 took the count")
        request(0x01, 0x0B, value: 1, index: 2)
        _ = device.isochronousIn(endpoint: 0x82, maximum: 98)
        device.reset()
        #expect(sound.microphoneStreamEnded().frames == 0, "the reset took the count")
    }

    @Test func declaresItsIsochronousEndpointsByAlternate() {
        #expect(device.isochronousEndpoints().isEmpty)
        _ = request(0x00, 0x09, value: 1)
        #expect(device.isochronousEndpoints().isEmpty, "alternates 0 have no endpoints")
        _ = request(0x01, 0x0B, value: 1, index: 1)
        _ = request(0x01, 0x0B, value: 1, index: 2)
        #expect(
            device.isochronousEndpoints() == [
                0x01: USBIsochronousEndpoint(interval: 8, packetSize: 196),
                0x81: USBIsochronousEndpoint(interval: 8, packetSize: 4),
                0x82: USBIsochronousEndpoint(interval: 8, packetSize: 98),
            ])
    }

    @Test func savesAndRestoresItsAlternates() throws {
        _ = request(0x00, 0x09, value: 1)
        _ = request(0x01, 0x0B, value: 1, index: 2)
        let saved = try device.capture()
        let restored = USBAudioDevice(
            sound: MachineSound(settings: .quiet, host: nil, report: { _ in }, perform: { $0() }))
        try restored.restore(saved)
        #expect(Set(restored.isochronousEndpoints().keys) == [0x82])
        guard case .audio(var state) = saved else { throw AudioTestFailure.notAudio }
        state.standard.alternates = [0, 2, 0]
        #expect(throws: HypervisorError.self) { try restored.restore(.audio(state)) }
        #expect(throws: HypervisorError.self) { try restored.restore(.stateless) }
    }

    static func contains(_ bytes: [UInt8], _ part: [UInt8]) -> Bool {
        bytes.indices.contains { start in Array(bytes[start...].prefix(part.count)) == part }
    }
}

enum AudioTestFailure: Error {
    case notAudio
}
