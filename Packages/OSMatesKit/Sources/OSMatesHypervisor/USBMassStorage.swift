import Foundation

// A USB mass storage device with one logical unit, an optical drive, over Bulk-Only Transport 1.0, whose section
// numbers these are. It never stalls a data phase: it pads what it sends and takes all it is sent, as 6.7 allows. The
// disc is read on a reader thread, never on the vCPU that rang the controller's doorbell: the bulk IN endpoint answers
// NAK until the bytes are in, and the device then wakes its port (ADR-0073). A read holds the disc it began on, which
// may leave or change meanwhile (ADR-0152).
final class USBMassStorage: USBBuiltInDevice, @unchecked Sendable {
    // `state`, `read`, `generation`, `wake`, `readDisc` and `drive` are guarded by `lock`.
    private static let bulkIn: UInt8 = 0x81
    private static let bulkOut: UInt8 = 0x02
    private static let commandSignature: UInt32 = 0x4342_5355
    private static let statusSignature: UInt32 = 0x5342_5355
    let speed = USBSpeed.high
    private let drive: OpticalDrive
    private let serial: String
    private let lock = NSLock()
    private var state = State()
    private let reader: BlockIOThreads
    // The bytes of the disc a READ's data phase sends next, or the read that fetches them.
    private var read: Read?
    // A reset or a new command drops a read in flight.
    private var generation = 0
    private var wake: (@Sendable () -> Void)?
    // The disc a READ's data phase reads, as its command found it, until that phase ends: an ejected disc closes once
    // no read holds it.
    private var readDisc: OpticalDisc?
    // Told of the disc the guest ejected, outside `lock`.
    private let ejected: @Sendable (OpticalDisc) -> Void

    private struct Read {
        var generation: Int
        var offset: UInt64
        var count: Int
        // Nil while the reader fetches them.
        var bytes: Data?
        var failed = false
    }

    // What one read fetches at most, a part of the controller's.
    static let readSize = 1 << 20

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
    init(
        drive: OpticalDrive, serial: String,
        reader: BlockIOThreads = BlockIOThreads(name: "usb-storage", count: 1, bufferSize: USBMassStorage.readSize),
        ejected: @escaping @Sendable (OpticalDisc) -> Void = { _ in }
    ) {
        self.drive = drive
        self.serial = serial
        self.reader = reader
        self.ejected = ejected
    }

    // MARK: - The disc (ADR-0152)

    // In place of the disc there was, if any.
    func insert(_ disc: OpticalDisc) {
        lock.withLock {
            drive.insert(disc)
            cutRead(with: .mediumMayHaveChanged)
        }
    }

    func eject(force: Bool) -> OpticalDrive.Ejection {
        lock.withLock {
            let ejection = drive.eject(force: force)
            if ejection == .ejected {
                cutRead(with: .noMedium)
            }
            return ejection
        }
    }

    var disc: (disc: OpticalDisc?, isHeld: Bool) {
        lock.withLock { (drive.disc, drive.isRemovalPrevented) }
    }

    // Under `lock`, once the disc left or changed: a READ whose data phase is under way ends failed, with the residue of
    // what was left and the sense the host then reads.
    private func cutRead(with sense: OpticalDrive.Sense) {
        guard case .dataIn(var phase) = state.phase, case .medium = phase.source else { return }
        dropRead()
        drive.readFailed(sense)
        if state.status == .passed {
            state.status = .failed
            state.residue = UInt32(phase.left)
        }
        phase.source = .checkCondition
        state.phase = .dataIn(phase)
    }

    func connect(wake: @escaping @Sendable () -> Void) {
        lock.withLock { self.wake = wake }
    }

    // Once the controller has stopped: waits for a read in flight.
    func stop() {
        reader.stop()
    }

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

    // A data phase is checked against the disc it was saved with; the disc there is now may differ, which the drive
    // reconciles and which cuts that phase (ADR-0152).
    func restore(_ saved: DeviceState) throws {
        guard case .massStorage(let saved) = saved else { throw DeviceState.mismatch("a USB DVD-ROM drive", saved) }
        let name = "a USB DVD-ROM drive"
        // A disc's blocks fit READ CAPACITY's 32 bits, as OpticalDisc caps them.
        guard (saved.drive.disc ?? 0) <= 1 << 32 else { throw DeviceState.invalid(name, "has a disc larger than any") }
        let sectors = (saved.drive.disc ?? 0) * UInt64(OpticalDrive.blockSize)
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
            // A data phase under way reads the disc again from where it was, if it is the one it read.
            dropRead()
            if case .dataIn(let phase) = saved.phase, case .medium = phase.source {
                readDisc = drive.disc
            }
            if saved.drive.disc != drive.disc?.blocks {
                cutRead(with: drive.disc == nil ? .noMedium : .mediumMayHaveChanged)
            }
        }
    }

    // What one command's data phase holds at most: a CBW names at most 4 GiB, and no command here sends 1 MiB.
    private static let dataLimit = 1 << 20

    func reset() {
        lock.withLock {
            state = State()
            drive.reset()
            dropRead()
        }
    }

    private func dropRead() {
        generation &+= 1
        read = nil
        readDisc = nil
    }

    private func tellOfGuestEjection(_ disc: OpticalDisc?) {
        if let disc {
            ejected(disc)
        }
    }

    // MARK: - Bulk endpoints

    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        var ejectedNow: OpticalDisc?
        defer { tellOfGuestEjection(ejectedNow) }
        return lock.withLock {
            guard endpoint == Int(Self.bulkOut), state.standard.configuration != 0 else { return .pending }
            if case .invalid = state.phase { state.standard.halted.insert(Self.bulkOut) }
            guard !state.standard.halted.contains(Self.bulkOut) else { return .stalled }
            switch state.phase {
            case .command:
                begin([UInt8](data))
                ejectedNow = drive.takeGuestEjection()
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
                guard var part = relevant(of: &phase, count: count) else { return .pending }
                part.append(Data(count: count - part.count))
                phase.sent += count
                phase.left -= count
                if phase.left == 0 {
                    state.phase = .status
                    dropRead()
                } else {
                    state.phase = .dataIn(phase)
                }
                return .completed(part)
            // A transfer too short for the 13-byte CSW stalls, as QEMU's device does; the CSW waits for the next.
            case .status:
                guard length >= 13 else { return .stalled }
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
        dropRead()
        let expected = Int(Self.le32(wrapper, 8))
        let isIn = wrapper[12] & 0x80 != 0
        state.tag = Self.le32(wrapper, 4)
        state.residue = UInt32(expected)
        state.status = .passed
        let outcome = drive.execute(Array(wrapper[15..<15 + Int(wrapper[14])]))
        if case .medium = outcome, isIn, expected > 0 {
            readDisc = drive.disc
        }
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

    // The next `count` bytes of the data phase that the unit has; fewer once it has sent all it meant to. Nil while
    // the reader fetches the disc's.
    private func relevant(of phase: inout DataIn, count: Int) -> Data? {
        let available = max(0, min(count, phase.source.count - phase.sent))
        guard available > 0 else { return Data() }
        switch phase.source {
        case .data(let data):
            return data.subdata(in: data.startIndex + phase.sent..<data.startIndex + phase.sent + available)
        case .medium(let offset, let total):
            let position = offset + UInt64(phase.sent)
            guard let read, read.generation == generation else {
                startRead(at: position, count: min(total - phase.sent, max(available, Self.readSize)))
                return nil
            }
            guard !read.failed else {
                // The unit has the sense data; what the host got before this part is all that counts.
                drive.readFailed(readDisc === drive.disc ? .unrecoveredReadError : .noMedium)
                dropRead()
                if state.status == .passed {
                    state.status = .failed
                    state.residue = UInt32(phase.left)
                }
                phase.source = .checkCondition
                return Data()
            }
            guard let bytes = read.bytes else { return nil }
            guard position >= read.offset, position - read.offset + UInt64(available) <= UInt64(read.count) else {
                startRead(at: position, count: min(total - phase.sent, max(available, Self.readSize)))
                return nil
            }
            let start = Int(position - read.offset)
            return bytes.subdata(in: bytes.startIndex + start..<bytes.startIndex + start + available)
        case .good, .checkCondition, .parameters:
            return Data()
        }
    }

    // Under `lock`. The reader reads outside it, from the disc the command found, and wakes the port once the bytes
    // are in.
    private func startRead(at offset: UInt64, count: Int) {
        let generation = generation
        read = Read(generation: generation, offset: offset, count: count)
        guard let disc = readDisc else {
            read?.failed = true
            return
        }
        let submitted = reader.submit { [self] buffer in
            var data = Data(capacity: count)
            var isWhole = true
            // A part at a time, through the thread's buffer.
            while data.count < count, isWhole {
                let part = UnsafeMutableRawBufferPointer(rebasing: buffer[..<min(count - data.count, buffer.count)])
                isWhole = disc.read(at: offset + UInt64(data.count), into: part)
                if isWhole {
                    data.append(contentsOf: UnsafeRawBufferPointer(part))
                }
            }
            let wake = lock.withLock { () -> (@Sendable () -> Void)? in
                guard self.generation == generation, self.read?.generation == generation, self.read?.offset == offset
                else { return nil }
                self.read?.bytes = isWhole ? data : nil
                self.read?.failed = !isWhole
                return self.wake
            }
            wake?()
        }
        // A stopped reader leaves the machine with no more reads.
        if !submitted {
            read?.failed = true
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
            dropRead()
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
