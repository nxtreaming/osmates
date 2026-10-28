import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Drives the device as a host's Bulk-Only Transport driver does, through the thirteen cases of the specification's
// section 6.7; the disc is 8 blocks that start with their number.
@Suite(.timeLimit(.minutes(1))) final class USBMassStorageTests {
    let image: URL
    let device: USBMassStorage

    struct Status: Equatable {
        var tag: UInt32
        var residue: UInt32
        var code: UInt8
    }

    static let inquiry: [UInt8] = [0x12, 0, 0, 0, 36, 0]
    static let testUnitReady: [UInt8] = [0x00, 0, 0, 0, 0, 0]
    // MODE SELECT (10) of the Read/Write Error Recovery page with Transfer Block set, and its 20 bytes.
    static let modeSelect: [UInt8] = [0x55, 0x10, 0, 0, 0, 0, 0, 0, 20, 0]
    static let parameters = Data([UInt8](repeating: 0, count: 8) + [0x01, 0x0A, 0x20, 0, 0, 0, 0, 0, 0, 0, 0, 0])

    init() throws {
        image = FileManager.default.temporaryDirectory.appending(path: "osmates-disc-\(UUID().uuidString).iso")
        var contents = Data(count: 8 * OpticalDrive.blockSize)
        for block in 0..<8 {
            contents[block * OpticalDrive.blockSize] = UInt8(block)
        }
        try contents.write(to: image)
        device = USBMassStorage(drive: try OpticalDrive(image: image, serial: "0123456789AB"), serial: "0123456789AB")
    }

    deinit {
        try? FileManager.default.removeItem(at: image)
    }

    // MARK: - Host

    func configure() {
        #expect(device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data()) != nil)
    }

    // Configures the device and takes the unit attention conditions of the drive's reset.
    func ready() {
        configure()
        for _ in 0..<2 {
            #expect(command(Self.testUnitReady, expecting: 0) == .completed(Data()))
            #expect(status()?.code == 1)
        }
    }

    // Sends a Command Block Wrapper.
    func command(_ cdb: [UInt8], expecting length: UInt32, out: Bool = false, tag: UInt32 = 0x1234_5678) -> USBTransfer
    {
        var wrapper = Data("USBC".utf8)
        for value in [tag, length] {
            withUnsafeBytes(of: value.littleEndian) { wrapper.append(contentsOf: $0) }
        }
        wrapper.append(contentsOf: [out ? 0x00 : 0x80, 0, UInt8(cdb.count)])
        wrapper.append(contentsOf: cdb + [UInt8](repeating: 0, count: 16 - cdb.count))
        return device.transferOut(endpoint: 2, data: wrapper)
    }

    func dataIn(_ length: Int) -> Data? {
        guard case .completed(let data) = device.transferInWhenReady(endpoint: 1, length: length) else { return nil }
        return data
    }

    // Reads the Command Status Wrapper.
    func status() -> Status? {
        guard let wrapper = dataIn(13).map({ [UInt8]($0) }), wrapper.count == 13,
            Array(wrapper[..<4]) == Array("USBS".utf8)
        else { return nil }
        func word(_ offset: Int) -> UInt32 {
            wrapper[offset..<offset + 4].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        }
        return Status(tag: word(4), residue: word(8), code: wrapper[12])
    }

    func sense() -> [UInt8] {
        guard command([0x03, 0, 0, 0, 18, 0], expecting: 18) == .completed(Data()), let data = dataIn(18),
            status()?.code == 0
        else { return [] }
        return [data[2], data[12], data[13]]
    }

    // MARK: - Tests

    @Test func describesAHighSpeedBulkOnlyDevice() throws {
        func descriptor(_ type: UInt16, index: UInt16 = 0) -> [UInt8]? {
            device.control(
                USBSetup(requestType: 0x80, request: 0x06, value: type << 8 | index, length: 255), data: Data()
            )
            .map { [UInt8]($0) }
        }
        let deviceDescriptor = try #require(descriptor(1))
        #expect(deviceDescriptor.count == 18)
        #expect(Array(deviceDescriptor[2..<8]) == [0x00, 0x02, 0, 0, 0, 64], "USB 2.0 with 64-byte control packets")
        #expect(Array(deviceDescriptor[8..<12]) == [0x09, 0x12, 0x03, 0x00])
        let configuration = try #require(descriptor(2))
        #expect(configuration.count == 32 && configuration[2] == 32)
        #expect(Array(configuration[14..<17]) == [0x08, 0x06, 0x50], "mass storage, SCSI, Bulk-Only")
        #expect(Array(configuration[18..<25]) == [7, 5, 0x81, 2, 0x00, 0x02, 0])
        #expect(Array(configuration[25..<32]) == [7, 5, 0x02, 2, 0x00, 0x02, 0])
        #expect(descriptor(6) == [10, 6, 0x00, 0x02, 0, 0, 0, 64, 1, 0])
        let fullSpeed = try #require(descriptor(7))
        #expect(fullSpeed[1] == 7 && Array(fullSpeed[22..<24]) == [64, 0], "64-byte bulk packets at full speed")
        #expect(descriptor(3, index: 3) == [26, 3] + "0123456789AB".utf8.flatMap { [$0, 0] }, "the serial number")
        #expect(device.control(USBSetup(requestType: 0xA1, request: 0xFE, length: 1), data: Data()) == Data([0]))
        #expect(device.speed == USBSpeed.high)
    }

    @Test func runsACommandThroughItsThreePhases() throws {
        #expect(command(Self.inquiry, expecting: 36) == .pending, "not configured yet")
        configure()
        #expect(device.transferIn(endpoint: 1, length: 13) == .pending, "nothing to send before a command")
        #expect(command(Self.inquiry, expecting: 36) == .completed(Data()))
        #expect(command(Self.inquiry, expecting: 36) == .pending, "data is due first")
        let data = try #require(dataIn(36))
        #expect(data.count == 36 && data[0] == 0x05)
        #expect(status() == Status(tag: 0x1234_5678, residue: 0, code: 0))
        #expect(device.transferIn(endpoint: 1, length: 13) == .pending)
    }

    // Cases 4 and 5: the host expects more than the unit sends.
    @Test func fillsWhatTheHostExpectsBeyondTheData() throws {
        ready()
        #expect(command(Self.inquiry, expecting: 64) == .completed(Data()))
        let data = try #require(dataIn(64))
        #expect(data.count == 64 && data[0] == 0x05 && data[36...].allSatisfy { $0 == 0 })
        #expect(status() == Status(tag: 0x1234_5678, residue: 28, code: 0))

        #expect(command([0xFF, 0, 0, 0, 0, 0], expecting: 16, tag: 7) == .completed(Data()))
        #expect(dataIn(512) == Data(count: 16))
        #expect(status() == Status(tag: 7, residue: 16, code: 1), "the command failed")
        #expect(sense() == [5, 0x20, 0])
    }

    // Case 6 in parts, as a host that splits the data phase reads it.
    @Test func readsTheDiscInTheHostsParts() throws {
        ready()
        #expect(command([0x28, 0, 0, 0, 0, 2, 0, 0, 3, 0], expecting: 3 * 2048) == .completed(Data()))
        let first = try #require(dataIn(4096))
        #expect(first.count == 4096 && first[0] == 2 && first[2048] == 3)
        let rest = try #require(dataIn(4096))
        #expect(rest.count == 2048 && rest[0] == 4, "the phase ends short of what was asked")
        #expect(status() == Status(tag: 0x1234_5678, residue: 0, code: 0))
    }

    // The fuzz target's crash-5bf2adcbbdc5: a host that reads the CSW into fewer than its 13 bytes (ADR-0103).
    @Test func aStatusReadShorterThanItsWrapperStalls() throws {
        ready()
        #expect(command(Self.testUnitReady, expecting: 0, tag: 9) == .completed(Data()))
        #expect(device.transferIn(endpoint: 1, length: 12) == .stalled)
        #expect(status() == Status(tag: 9, residue: 0, code: 0), "the CSW waits for a transfer that holds it")
    }

    // Cases 2, 3, 7, 8, 10 and 13.
    @Test func reportsAPhaseErrorWhenHostAndUnitDisagree() throws {
        ready()
        #expect(command(Self.inquiry, expecting: 0) == .completed(Data()))
        #expect(status()?.code == 2, "the unit had data for a host that expects none")
        #expect(command(Self.modeSelect, expecting: 0) == .completed(Data()))
        #expect(status()?.code == 2, "the unit wanted data from a host that sends none")

        #expect(command([0x28, 0, 0, 0, 0, 1, 0, 0, 2, 0], expecting: 2048) == .completed(Data()))
        #expect(dataIn(4096).map { [$0.count, Int($0[0])] } == [2048, 1], "what the host expects, and no more")
        #expect(status()?.code == 2)

        #expect(command(Self.modeSelect, expecting: 20) == .completed(Data()))
        #expect(dataIn(20) == Data(count: 20), "fill for a host that expects data from a unit that wants some")
        #expect(status()?.code == 2)

        #expect(command(Self.inquiry, expecting: 36, out: true) == .completed(Data()))
        #expect(device.transferIn(endpoint: 1, length: 13) == .pending, "the host's data is due first")
        #expect(device.transferOut(endpoint: 2, data: Data(count: 36)) == .completed(Data()))
        #expect(status()?.code == 2)

        #expect(command(Self.modeSelect, expecting: 10, out: true) == .completed(Data()))
        #expect(device.transferOut(endpoint: 2, data: Self.parameters.prefix(10)) == .completed(Data()))
        #expect(status()?.code == 2, "the host sends less than the unit wants")

        // The page stayed as it was.
        #expect(command([0x5A, 0, 0x01, 0, 0, 0, 0, 0, 20, 0], expecting: 20) == .completed(Data()))
        #expect(dataIn(20)?[10] == 0)
        #expect(status()?.code == 0)
    }

    // Cases 9, 11 and 12.
    @Test func takesWhatTheHostSends() throws {
        ready()
        #expect(command(Self.modeSelect, expecting: 20, out: true) == .completed(Data()))
        #expect(device.transferOut(endpoint: 2, data: Self.parameters.prefix(8)) == .completed(Data()))
        #expect(device.transferOut(endpoint: 2, data: Self.parameters.dropFirst(8)) == .completed(Data()))
        #expect(status() == Status(tag: 0x1234_5678, residue: 0, code: 0))
        #expect(command([0x5A, 0, 0x01, 0, 0, 0, 0, 0, 20, 0], expecting: 20) == .completed(Data()))
        #expect(dataIn(20)?[10] == 0x20, "Transfer Block is set")
        #expect(status()?.code == 0)

        #expect(command(Self.modeSelect, expecting: 28, out: true) == .completed(Data()))
        #expect(device.transferOut(endpoint: 2, data: Self.parameters + Data(count: 8)) == .completed(Data()))
        #expect(status() == Status(tag: 0x1234_5678, residue: 8, code: 0), "8 bytes more than the unit wanted")

        var refused = Self.parameters
        refused[11] = 5
        #expect(command(Self.modeSelect, expecting: 20, out: true) == .completed(Data()))
        #expect(device.transferOut(endpoint: 2, data: refused) == .completed(Data()))
        #expect(status()?.code == 1)
        #expect(sense() == [5, 0x26, 0])

        #expect(command(Self.testUnitReady, expecting: 12, out: true) == .completed(Data()))
        #expect(device.transferOut(endpoint: 2, data: Data(count: 12)) == .completed(Data()))
        #expect(status() == Status(tag: 0x1234_5678, residue: 12, code: 0), "data for a unit that wants none")
    }

    @Test func stallsAfterAnInvalidWrapperUntilAResetRecovery() {
        ready()
        func clearHalt(_ endpoint: UInt16) {
            #expect(device.control(USBSetup(requestType: 0x02, request: 0x01, index: endpoint), data: Data()) != nil)
        }
        #expect(device.transferOut(endpoint: 2, data: Data(count: 31)) == .completed(Data()), "no signature")
        #expect(device.transferIn(endpoint: 1, length: 13) == .stalled)
        #expect(command(Self.inquiry, expecting: 36) == .stalled)

        // Clearing the halts alone is not a Reset Recovery.
        clearHalt(0x81)
        clearHalt(0x02)
        #expect(device.transferIn(endpoint: 1, length: 13) == .stalled)
        #expect(command(Self.inquiry, expecting: 36) == .stalled)
        // The reset leaves the halts in place.
        #expect(device.control(USBSetup(requestType: 0x21, request: 0xFF), data: Data()) != nil)
        #expect(device.transferIn(endpoint: 1, length: 13) == .stalled)
        #expect(command(Self.inquiry, expecting: 36) == .stalled)
        let halted = USBSetup(requestType: 0x82, request: 0x00, index: 0x81, length: 2)
        #expect(device.control(halted, data: Data()) == Data([1, 0]))
        clearHalt(0x81)
        clearHalt(0x02)
        #expect(command(Self.inquiry, expecting: 36) == .completed(Data()))
        #expect(dataIn(36)?.count == 36)
        #expect(status()?.code == 0)

        // A command for a logical unit the device lacks is no better.
        var wrapper = Data("USBC".utf8) + Data(count: 27)
        wrapper[13] = 1
        wrapper[14] = 6
        #expect(device.transferOut(endpoint: 2, data: wrapper) == .completed(Data()))
        #expect(device.transferIn(endpoint: 1, length: 13) == .stalled)
    }

    @Test func abandonsACommandAtAMassStorageReset() {
        ready()
        #expect(command([0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0], expecting: 2048) == .completed(Data()))
        #expect(device.control(USBSetup(requestType: 0x21, request: 0xFF), data: Data()) != nil)
        #expect(device.transferIn(endpoint: 1, length: 2048) == .pending, "no data phase any more")
        #expect(command(Self.testUnitReady, expecting: 0, tag: 9) == .completed(Data()))
        #expect(status() == Status(tag: 9, residue: 0, code: 0))
    }

    @Test func startsOverWhenItsPortResets() {
        ready()
        #expect(command([0x28, 0, 0, 0, 0, 0, 0, 0, 1, 0], expecting: 2048) == .completed(Data()))
        device.reset()
        #expect(device.transferIn(endpoint: 1, length: 2048) == .pending, "not configured")
        configure()
        #expect(command(Self.testUnitReady, expecting: 0) == .completed(Data()))
        #expect(status()?.code == 1, "the drive reports its reset again")
        #expect(sense() == [6, 0x29, 0])
    }
}

extension USBMassStorage {
    // An IN transfer as the controller makes it again once the device wakes its port: the disc's bytes come from the
    // reader thread (ADR-0073).
    func transferInWhenReady(endpoint: Int, length: Int, within limit: Duration = .seconds(5)) -> USBTransfer {
        let deadline = ContinuousClock.now + limit
        while true {
            let transfer = transferIn(endpoint: endpoint, length: length)
            guard transfer == .pending, ContinuousClock.now < deadline else { return transfer }
            Thread.sleep(forTimeInterval: 0.001)
        }
    }
}

// The disc is read on the device's reader, never on the thread that rang the doorbell (ADR-0073).
@Suite(.timeLimit(.minutes(1))) final class USBMassStorageReaderTests {
    let image: URL
    let wakes = DispatchSemaphore(value: 0)

    // pread(2), held until the test lets it go, or failing.
    final class Disc: Sendable {
        let gate = DispatchSemaphore(value: 0)
        let state = Mutex((held: false, fails: false, threads: [UInt64]()))

        func read(_ descriptor: Int32, _ buffer: UnsafeMutableRawPointer, _ count: Int, _ offset: off_t) -> Int {
            var thread: UInt64 = 0
            pthread_threadid_np(nil, &thread)
            let (held, fails) = state.withLock { state -> (Bool, Bool) in
                state.threads.append(thread)
                return (state.held, state.fails)
            }
            if held { gate.wait() }
            return fails ? -1 : pread(descriptor, buffer, count, offset)
        }
    }

    init() throws {
        image = FileManager.default.temporaryDirectory.appending(path: "osmates-disc-\(UUID().uuidString).iso")
        var contents = Data(count: 1024 * OpticalDrive.blockSize)
        for block in 0..<1024 {
            contents[block * OpticalDrive.blockSize] = UInt8(truncatingIfNeeded: block)
            contents[block * OpticalDrive.blockSize + 1] = UInt8(truncatingIfNeeded: block >> 8)
        }
        try contents.write(to: image)
    }

    deinit {
        try? FileManager.default.removeItem(at: image)
    }

    func device(_ disc: Disc) throws -> USBMassStorage {
        let device = USBMassStorage(
            drive: try OpticalDrive(image: image, serial: "0123456789AB", readImage: disc.read), serial: "0123456789AB")
        let wakes = wakes
        device.connect { wakes.signal() }
        #expect(device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data()) != nil)
        for _ in 0..<2 {
            #expect(command([0x00, 0, 0, 0, 0, 0], expecting: 0, to: device) == .completed(Data()))
            _ = device.transferIn(endpoint: 1, length: 13)
        }
        return device
    }

    func command(_ cdb: [UInt8], expecting length: UInt32, to device: USBMassStorage) -> USBTransfer {
        var wrapper = Data("USBC".utf8)
        for value in [UInt32(0x1234_5678), length] {
            withUnsafeBytes(of: value.littleEndian) { wrapper.append(contentsOf: $0) }
        }
        wrapper.append(contentsOf: [0x80, 0, UInt8(cdb.count)])
        wrapper.append(contentsOf: cdb + [UInt8](repeating: 0, count: 16 - cdb.count))
        return device.transferOut(endpoint: 2, data: wrapper)
    }

    // READ (10) of `count` blocks from `first`.
    static func read(_ first: UInt32, count: UInt16) -> [UInt8] {
        [
            0x28, 0, UInt8(first >> 24), UInt8(first >> 16 & 0xFF), UInt8(first >> 8 & 0xFF), UInt8(first & 0xFF), 0,
            UInt8(count >> 8), UInt8(count & 0xFF), 0,
        ]
    }

    @Test func readsTheDiscOffTheCallersThread() throws {
        let disc = Disc()
        disc.state.withLock { $0.held = true }
        let device = try device(disc)
        #expect(command(Self.read(2, count: 1), expecting: 2048, to: device) == .completed(Data()))
        let asked = ContinuousClock.now
        #expect(device.transferIn(endpoint: 1, length: 2048) == .pending, "a NAK while the disc is read")
        #expect(ContinuousClock.now - asked < .milliseconds(100))
        #expect(device.transferIn(endpoint: 1, length: 2048) == .pending, "one read at a time")
        disc.gate.signal()
        #expect(wakes.wait(timeout: .now() + 5) == .success, "the device wakes its port")
        guard case .completed(let data) = device.transferIn(endpoint: 1, length: 2048) else {
            Issue.record("no data after the wake")
            return
        }
        #expect(data.count == 2048 && data[0] == 2)
        var caller: UInt64 = 0
        pthread_threadid_np(nil, &caller)
        #expect(!disc.state.withLock { $0.threads }.contains(caller))
        device.stop()
    }

    @Test func readsAOneMebibyteReadInParts() throws {
        let device = try device(Disc())
        #expect(command(Self.read(7, count: 512), expecting: 1 << 20, to: device) == .completed(Data()))
        var received = Data()
        while received.count < 1 << 20 {
            guard case .completed(let part) = device.transferInWhenReady(endpoint: 1, length: 64 << 10) else {
                Issue.record("no part at \(received.count)")
                return
            }
            received.append(part)
        }
        for block in stride(from: 0, to: 512, by: 37) {
            let offset = block * OpticalDrive.blockSize
            #expect(Int(received[offset]) | Int(received[offset + 1]) << 8 == block + 7, "block \(block)")
        }
        guard case .completed(let wrapper) = device.transferInWhenReady(endpoint: 1, length: 13) else {
            Issue.record("no status")
            return
        }
        #expect(wrapper.last == 0, "passed")
        device.stop()
    }

    @Test func aFailedReadLeavesTheSense() throws {
        let disc = Disc()
        disc.state.withLock { $0.fails = true }
        let device = try device(disc)
        #expect(command(Self.read(0, count: 2), expecting: 4096, to: device) == .completed(Data()))
        #expect(device.transferInWhenReady(endpoint: 1, length: 4096) == .completed(Data(count: 4096)))
        guard case .completed(let wrapper) = device.transferInWhenReady(endpoint: 1, length: 13) else {
            Issue.record("no status")
            return
        }
        let residue = wrapper[8..<12].reversed().reduce(0) { $0 << 8 | UInt32($1) }
        #expect(wrapper.last == 1 && residue == 4096, "failed, with nothing of the data counted")
        disc.state.withLock { $0.fails = false }
        #expect(command([0x03, 0, 0, 0, 18, 0], expecting: 18, to: device) == .completed(Data()))
        guard case .completed(let sense) = device.transferInWhenReady(endpoint: 1, length: 18) else {
            Issue.record("no sense")
            return
        }
        #expect([sense[2], sense[12]] == [3, 0x11], "unrecovered read error")
        device.stop()
    }

    @Test func aResetDropsAReadInFlight() throws {
        let disc = Disc()
        disc.state.withLock { $0.held = true }
        let device = try device(disc)
        #expect(command(Self.read(1, count: 1), expecting: 2048, to: device) == .completed(Data()))
        #expect(device.transferIn(endpoint: 1, length: 2048) == .pending)
        device.reset()
        disc.state.withLock { $0.held = false }
        disc.gate.signal()
        #expect(wakes.wait(timeout: .now() + 0.5) == .timedOut, "the dropped read wakes nothing")
        #expect(device.transferIn(endpoint: 1, length: 2048) == .pending, "not configured")
        device.stop()
    }

    @Test func stopEndsTheReader() throws {
        let device = try device(Disc())
        device.stop()
        #expect(command(Self.read(0, count: 1), expecting: 2048, to: device) == .completed(Data()))
        #expect(device.transferIn(endpoint: 1, length: 2048) == .pending)
        #expect(device.transferIn(endpoint: 1, length: 2048) == .completed(Data(count: 2048)), "nothing more is read")
    }
}
