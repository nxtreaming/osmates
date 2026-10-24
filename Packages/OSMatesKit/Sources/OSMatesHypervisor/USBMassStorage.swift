import Foundation

// A USB mass storage device with one logical unit, an optical drive, over Bulk-Only Transport 1.0, whose section
// numbers these are. It never stalls a data phase: it pads what it sends and takes all it is sent, as 6.7 allows.
final class USBMassStorage: USBDevice, @unchecked Sendable {
    // `state` and `drive` are guarded by `lock`.
    private static let bulkIn: UInt8 = 0x81
    private static let bulkOut: UInt8 = 0x02
    private static let commandSignature: UInt32 = 0x4342_5355
    private static let statusSignature: UInt32 = 0x5342_5355
    let speed = USBSpeed.high
    private let drive: OpticalDrive
    private let serial: String
    private let lock = NSLock()
    private var state = State()

    enum Phase: Codable, Equatable, Sendable {
        case command
        case dataIn(DataIn)
        case dataOut(DataOut)
        case status
        // A CBW that was not valid: both bulk endpoints stall until a Reset Recovery (6.6.1).
        case invalid
    }

    struct DataIn: Codable, Equatable, Sendable {
        // What the unit sends, if anything, and how much of it has gone; zeros fill what the host expects beyond it.
        var source: SCSIOutcome
        var sent = 0
        var left: Int
    }

    struct DataOut: Codable, Equatable, Sendable {
        // The first `wanted` bytes are the command's parameters; the rest the device takes and drops.
        var wanted: Int
        var parameters = Data()
        var left: Int
    }

    enum Status: UInt8, Codable, Sendable {
        case passed, failed, phaseError
    }

    private struct State {
        var standard = USBStandardRequests()
        var phase = Phase.command
        var tag: UInt32 = 0
        var residue: UInt32 = 0
        var status = Status.passed
    }

    // `serial` is 12 or more of the digits 0 to 9 and A to F, as 4.1.1 has it.
    init(drive: OpticalDrive, serial: String) {
        self.drive = drive
        self.serial = serial
    }

    func connect(wake: @escaping @Sendable () -> Void) {}

    // MARK: - Saved state (ADR-0064)

    struct SavedState: Codable, Equatable, Sendable {
        var standard: USBStandardRequests.SavedState
        var phase: Phase
        var tag: UInt32
        var residue: UInt32
        var status: Status
        var drive: OpticalDrive.SavedState
    }

    func capture() -> DeviceState {
        lock.withLock {
            .massStorage(
                SavedState(
                    standard: state.standard.saved, phase: state.phase, tag: state.tag, residue: state.residue,
                    status: state.status, drive: drive.saved))
        }
    }

    func restore(_ saved: DeviceState) throws {
        guard case .massStorage(let saved) = saved else { throw DeviceState.mismatch("a USB DVD-ROM drive", saved) }
        let name = "a USB DVD-ROM drive"
        let sectors = drive.blocks * UInt64(OpticalDrive.blockSize)
        switch saved.phase {
        case .dataIn(let phase):
            let fits =
                switch phase.source {
                case .medium(let offset, let count):
                    count >= 0 && offset <= sectors && UInt64(count) <= sectors - offset
                case .data(let data): data.count <= Self.dataLimit
                case .good, .checkCondition, .parameters: true
                }
            // What has gone and what is left make the CBW's length, 32 bits.
            guard fits, (0...Int(UInt32.max)).contains(phase.sent),
                (0...Int(UInt32.max) - phase.sent).contains(phase.left)
            else { throw DeviceState.invalid(name, "has a data phase outside its disc") }
        case .dataOut(let phase):
            guard (0...Self.dataLimit).contains(phase.wanted), phase.parameters.count <= phase.wanted,
                (0...Int(UInt32.max)).contains(phase.left)
            else { throw DeviceState.invalid(name, "has a data phase it cannot be in") }
        case .command, .status, .invalid:
            break
        }
        try lock.withLock {
            var restored = State()
            try restored.standard.restore(saved.standard, endpoints: [Self.bulkIn, Self.bulkOut], device: name)
            try drive.restore(saved.drive)
            restored.phase = saved.phase
            restored.tag = saved.tag
            restored.residue = saved.residue
            restored.status = saved.status
            state = restored
        }
    }

    // What one command's data phase holds at most: a CBW names at most 4 GiB, and no command here sends 1 MiB.
    private static let dataLimit = 1 << 20

    func reset() {
        lock.withLock {
            state = State()
            drive.reset()
        }
    }

    // MARK: - Bulk endpoints

    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        lock.withLock {
            guard endpoint == Int(Self.bulkOut), state.standard.configuration != 0 else { return .pending }
            if case .invalid = state.phase { state.standard.halted.insert(Self.bulkOut) }
            guard !state.standard.halted.contains(Self.bulkOut) else { return .stalled }
            switch state.phase {
            case .command:
                begin([UInt8](data))
                return .completed(Data())
            case .dataOut(var phase):
                let count = min(data.count, phase.left)
                phase.parameters.append(data.prefix(min(count, phase.wanted - phase.parameters.count)))
                phase.left -= count
                state.phase = .dataOut(phase)
                if phase.left == 0 {
                    if phase.wanted > 0, !drive.receive(phase.parameters) { state.status = .failed }
                    state.phase = .status
                }
                return .completed(Data())
            // The device takes nothing while it has data or status to send.
            case .dataIn, .status, .invalid:
                return .pending
            }
        }
    }

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        lock.withLock {
            guard endpoint == Int(Self.bulkIn & 0x0F), state.standard.configuration != 0 else { return .pending }
            if case .invalid = state.phase { state.standard.halted.insert(Self.bulkIn) }
            guard !state.standard.halted.contains(Self.bulkIn) else { return .stalled }
            switch state.phase {
            case .dataIn(var phase):
                let count = min(length, phase.left)
                var part = relevant(of: &phase, count: count)
                part.append(Data(count: count - part.count))
                phase.sent += count
                phase.left -= count
                state.phase = phase.left == 0 ? .status : .dataIn(phase)
                return .completed(part)
            case .status:
                state.phase = .command
                return .completed(
                    Data(
                        Self.le(Self.statusSignature) + Self.le(state.tag) + Self.le(state.residue)
                            + [state.status.rawValue]))
            case .command, .dataOut, .invalid:
                return .pending
            }
        }
    }

    // The CBW (5.1) and which of the thirteen cases of 6.7 its command makes.
    private func begin(_ wrapper: [UInt8]) {
        guard wrapper.count == 31, Self.le32(wrapper, 0) == Self.commandSignature, wrapper[13] == 0,
            (1...16).contains(wrapper[14])
        else {
            state.phase = .invalid
            state.standard.halted = [Self.bulkIn, Self.bulkOut]
            return
        }
        let expected = Int(Self.le32(wrapper, 8))
        let isIn = wrapper[12] & 0x80 != 0
        state.tag = Self.le32(wrapper, 4)
        state.residue = UInt32(expected)
        state.status = .passed
        let outcome = drive.execute(Array(wrapper[15..<15 + Int(wrapper[14])]))
        var wanted = 0
        switch outcome {
        case .good:
            break
        case .checkCondition:
            state.status = .failed
        case .data, .medium:
            // The unit sends: the host expects that much or more (cases 5 and 6), or disagrees (2, 7 and 10).
            let count = outcome.count
            if isIn, expected >= count, expected > 0 {
                state.residue = UInt32(expected - count)
            } else {
                state.status = .phaseError
            }
        case .parameters(let count):
            // The unit receives: the host sends that much or more (cases 11 and 12), or disagrees (3, 8 and 13).
            if !isIn, expected >= count {
                wanted = count
                state.residue = UInt32(expected - count)
            } else {
                state.status = .phaseError
                drive.abandon()
            }
        }
        if expected == 0 {
            state.phase = .status
        } else if isIn {
            state.phase = .dataIn(DataIn(source: outcome, left: expected))
        } else {
            state.phase = .dataOut(DataOut(wanted: wanted, left: expected))
        }
    }

    // The next `count` bytes of the data phase that the unit has; fewer once it has sent all it meant to.
    private func relevant(of phase: inout DataIn, count: Int) -> Data {
        let available = max(0, min(count, phase.source.count - phase.sent))
        guard available > 0 else { return Data() }
        switch phase.source {
        case .data(let data):
            return data.subdata(in: data.startIndex + phase.sent..<data.startIndex + phase.sent + available)
        case .medium(let offset, _):
            if let part = drive.read(at: offset + UInt64(phase.sent), count: available) { return part }
            // The unit has the sense data; what the host got before this part is all that counts.
            if state.status == .passed {
                state.status = .failed
                state.residue = UInt32(phase.left)
            }
            phase.source = .checkCondition
            return Data()
        case .good, .checkCondition, .parameters:
            return Data()
        }
    }

    // MARK: - Control endpoint

    func control(_ setup: USBSetup, data: Data) -> Data? {
        lock.withLock {
            let reply = handle(setup)
            return reply.map { setup.isIn ? Data($0.prefix(Int(setup.length))) : Data() }
        }
    }

    private func handle(_ setup: USBSetup) -> Data? {
        switch state.standard.handle(setup, endpoints: [Self.bulkIn, Self.bulkOut]) {
        case .data(let reply): return reply
        case .stall: return nil
        case .unhandled: break
        }
        switch (setup.requestType, setup.request) {
        case (0x80, 0x06):
            return descriptor(type: UInt8(setup.value >> 8), index: UInt8(setup.value & 0xFF))
        // Bulk-Only Mass Storage Reset (3.1) readies the device for a CBW and leaves the endpoints' halts alone.
        case (0x21, 0xFF) where setup.value == 0 && setup.index == 0 && setup.length == 0:
            state.phase = .command
            drive.abandon()
            return Data()
        // Get Max LUN (3.2).
        case (0xA1, 0xFE) where setup.value == 0 && setup.index == 0 && setup.length == 1:
            return Data([0])
        default:
            return nil
        }
    }

    // MARK: - Descriptors

    private func descriptor(type: UInt8, index: UInt8) -> Data? {
        switch type {
        case 1: Data(deviceDescriptor)
        case 2 where index == 0: Data(configurationDescriptor(type: 2, packetSize: 512))
        case 3: USBDescriptor.string(index, of: [USBDescriptor.manufacturer, "OSMates DVD-ROM Drive", serial])
        case 6: Data(qualifierDescriptor)
        case 7 where index == 0: Data(configurationDescriptor(type: 7, packetSize: 64))
        default: nil
        }
    }

    // A high-speed device with a 64-byte control endpoint, one configuration and three strings.
    private var deviceDescriptor: [UInt8] {
        [18, 1] + USBDescriptor.le(0x0200) + [0, 0, 0, 64] + USBDescriptor.le(DeviceIdentifiers.opticalDrive.vendor)
            + USBDescriptor.le(DeviceIdentifiers.opticalDrive.product) + USBDescriptor.le(0x0100) + [1, 2, 3, 1]
    }

    // What the device is at full speed (USB 2.0, 9.6.2): the same, with the bulk packets of that speed.
    private var qualifierDescriptor: [UInt8] {
        [10, 6] + USBDescriptor.le(0x0200) + [0, 0, 0, 64, 1, 0]
    }

    // Bus powered, 100 mA; one interface of the SCSI transparent command set over Bulk-Only Transport.
    private func configurationDescriptor(type: UInt8, packetSize: UInt16) -> [UInt8] {
        let interface: [UInt8] = [9, 4, 0, 0, 2, 0x08, 0x06, 0x50, 0]
        let endpoints =
            [7, 5, Self.bulkIn, 2] + USBDescriptor.le(packetSize) + [0] + [7, 5, Self.bulkOut, 2]
            + USBDescriptor.le(packetSize) + [0]
        let total = UInt16(9 + interface.count + endpoints.count)
        return [9, type] + USBDescriptor.le(total) + [1, 1, 0, 0x80, 50] + interface + endpoints
    }

    private static func le(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }

    private static func le32(_ bytes: [UInt8], _ offset: Int) -> UInt32 {
        bytes[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
    }
}
