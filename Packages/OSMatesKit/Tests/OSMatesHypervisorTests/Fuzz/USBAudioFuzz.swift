import Foundation
import OSMatesDomain
import OSMatesTesting

@testable import OSMatesHypervisor

// OSMates Audio straight, as a guest's driver drives it: standard and UAC2 class requests, alternate settings, OUT
// packets of samples, IN packets of the feedback and the microphone, Missed Service; and between them the person's
// settings, macOS's answers, the Mac's frames, lost devices and the host's time, through a scripted Mac (ADR-0099).
enum USBAudioFuzz {
    enum HostOperation: Int, CaseIterable {
        case endpoints, prepare, play, take, missed, settings, agent, answer, frames, time, lose, status, check
    }

    static let addresses: [UInt8] = [USBAudioDevice.speaker, USBAudioDevice.feedback, USBAudioDevice.microphone]

    static let target = FuzzTarget(
        name: "usb-audio", maximumSize: 4096,
        words: [0, 1, 4, 8, 47 << 16, 48 << 16, 49 << 16, 98, 196, 226, 48_000, 0x0100, 0x0200],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let host = ScriptedSoundHost(pacedInput: true)
        let clock = MachineSoundTests.Clock()
        let settings = SoundSettings(muted: input.flag(), microphone: input.flag())
        let sound = MachineSound(
            settings: settings, host: host.host, report: { _ in }, now: { clock.now.withLock { $0 } }, perform: { $0() }
        )
        let device = USBAudioDevice(sound: sound)
        device.connect {}
        sound.announce()
        USBDeviceFuzz.run(device, &input) { input in
            step(device, sound, host, clock, &input)
        }
        sound.stop()
    }

    private static func step(
        _ device: USBAudioDevice, _ sound: MachineSound, _ host: ScriptedSoundHost, _ clock: MachineSoundTests.Clock,
        _ input: inout FuzzInput
    ) {
        let address = input.flag() ? addresses[input.choice(addresses.count)] : input.byte()
        switch HostOperation.allCases[input.choice(HostOperation.allCases.count)] {
        case .endpoints:
            for (address, endpoint) in device.isochronousEndpoints() {
                guard addresses.contains(address), endpoint.interval == USBAudioDevice.interval,
                    (1...USBAudioDevice.speakerPacket).contains(endpoint.packetSize)
                else { fatalError("usb-audio: an endpoint its descriptors do not have: \(address)") }
            }
        case .prepare:
            device.prepare()
        case .play:
            guard device.isochronousOut(endpoint: address, data: Data(input.bytes(upTo: 1024))) == .moved(Data()) else {
                fatalError("usb-audio: an OUT packet it did not take")
            }
        case .take:
            let maximum = Int(input.integer(UInt16.self) % 2048)
            guard case .moved(let data) = device.isochronousIn(endpoint: address, maximum: maximum) else {
                fatalError("usb-audio: an IN packet it did not have")
            }
            guard data.count <= maximum else { fatalError("usb-audio: an IN packet longer than asked") }
            if address == USBAudioDevice.microphone, data.count > USBAudioDevice.microphonePacket || data.count % 2 != 0
            {
                fatalError("usb-audio: a microphone packet of \(data.count) bytes")
            }
            if address == USBAudioDevice.feedback, data.count == 4 {
                let value = data.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }.littleEndian
                guard (47 << 16...49 << 16).contains(value) else { fatalError("usb-audio: feedback \(value)") }
            }
        case .missed:
            device.missedService(endpoint: address, count: Int(input.byte()))
        case .settings:
            sound.set(SoundSettings(muted: input.flag(), microphone: input.flag()))
        case .agent:
            sound.setAgentDrives(input.flag())
        case .answer:
            host.answer(input.flag())
        case .frames:
            let bytes = input.bytes(upTo: 1024)
            let frames = stride(from: 0, to: bytes.count - 1, by: 2).map {
                Int16(bitPattern: UInt16(bytes[$0]) | UInt16(bytes[$0 + 1]) << 8)
            }
            host.state.withLock { $0.microphone += frames }
        case .time:
            let step = Duration.milliseconds(Int(input.integer(UInt16.self) % 5000))
            clock.advance(step)
        case .lose:
            host.lose("the Mac's device went away")
        case .status:
            _ = sound.status()
        case .check:
            sound.check()
        }
    }

    // MARK: - Seeds, as USBAudioDeviceTests, MachineSoundTests and Windows' driver drive the device

    struct Program {
        var device = USBDeviceFuzz.Program()

        init(muted: Bool, microphone: Bool) {
            device.program.flag(muted)
            device.program.flag(microphone)
        }

        mutating func host(_ operation: HostOperation, address: UInt8 = 0) {
            device.operation(.host)
            device.program.flag(true)
            device.program.choice(addresses.firstIndex(of: address) ?? 0, of: addresses.count)
            device.program.choice(operation.rawValue, of: HostOperation.allCases.count)
        }

        mutating func play(_ samples: [Int16]) {
            host(.play, address: USBAudioDevice.speaker)
            device.program.bytes(samples.flatMap { [UInt8](withUnsafeBytes(of: $0.littleEndian) { Array($0) }) })
        }

        mutating func take(_ address: UInt8, maximum: UInt16) {
            host(.take, address: address)
            device.program.integer(maximum)
        }

        mutating func time(milliseconds: UInt16) {
            host(.time)
            device.program.integer(milliseconds)
        }

        mutating func configure() {
            device.describe(configurationLength: 226)
            device.control(USBSetup(requestType: 0x01, request: 0x0B, value: 1, index: 1))
            device.control(USBSetup(requestType: 0x01, request: 0x0B, value: 1, index: 2))
        }
    }

    static var seeds: [FuzzSeed] {
        // Windows' enumeration: the descriptors, both clocks' RANGE then CUR, a SET CUR that stalls, the alternates.
        var enumeration = Program(muted: true, microphone: false)
        enumeration.device.control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0600, length: 10))
        enumeration.device.control(USBSetup(requestType: 0x80, request: 0x06, value: 0x0700, length: 255))
        enumeration.configure()
        for clock: UInt16 in [1, 2] {
            enumeration.device.control(
                USBSetup(requestType: 0xA1, request: 0x02, value: 0x0100, index: clock << 8, length: 2))
            enumeration.device.control(
                USBSetup(requestType: 0xA1, request: 0x02, value: 0x0100, index: clock << 8, length: 14))
            enumeration.device.control(
                USBSetup(requestType: 0xA1, request: 0x01, value: 0x0100, index: clock << 8, length: 4))
        }
        enumeration.device.control(
            USBSetup(requestType: 0x21, request: 0x01, value: 0x0100, index: 0x0100, length: 4), [0x80, 0xBB, 0, 0])
        enumeration.device.control(USBSetup(requestType: 0x81, request: 0x0A, index: 1, length: 1))
        enumeration.host(.endpoints)
        enumeration.device.control(USBSetup(requestType: 0x01, request: 0x0B, value: 0, index: 1))
        enumeration.host(.endpoints)

        // Both streams for a few milliseconds, the microphone on and allowed, then a mute, an agent's lease, a lost
        // device, Missed Service and both streams stopped.
        var streams = Program(muted: false, microphone: true)
        streams.configure()
        streams.host(.answer)
        streams.device.program.flag(true)
        let tone = (0..<96).map { Int16(truncatingIfNeeded: $0 * 300 - 14_400) }
        for _ in 0..<4 {
            streams.play(tone)
            streams.take(USBAudioDevice.feedback, maximum: 4)
            streams.host(.frames)
            streams.device.program.bytes(tone.prefix(48).flatMap { [UInt8(truncatingIfNeeded: $0), 0] })
            streams.host(.prepare)
            streams.take(USBAudioDevice.microphone, maximum: 98)
            streams.time(milliseconds: 1)
        }
        streams.host(.status)
        streams.host(.missed, address: USBAudioDevice.speaker)
        streams.device.program.byte(3)
        streams.host(.settings)
        streams.device.program.flag(true)
        streams.device.program.flag(true)
        streams.host(.agent)
        streams.device.program.flag(true)
        streams.take(USBAudioDevice.microphone, maximum: 98)
        streams.host(.agent)
        streams.device.program.flag(false)
        streams.host(.lose)
        streams.time(milliseconds: 2500)
        streams.host(.check)
        streams.play(tone)
        streams.take(USBAudioDevice.microphone, maximum: 98)
        streams.device.control(USBSetup(requestType: 0x01, request: 0x0B, value: 0, index: 2))
        streams.host(.endpoints)

        return [
            FuzzSeed("enumeration", enumeration.device.program.bytes),
            FuzzSeed("streams", streams.device.program.bytes),
        ]
    }
}
