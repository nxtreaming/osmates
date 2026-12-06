import Foundation
import OSMatesDomain
import OSMatesExpectations
import OSMatesTPM
import Testing

@testable import OSMatesHypervisor

// Drives the CRB as Linux's tpm_crb and EDK2's Tpm2DeviceLibDTpm do, with a TPM that echoes commands (ADR-0105).
@Suite(.timeLimit(.minutes(1))) struct TPMCommandResponseBufferTests {
    typealias EchoTPM = TPMInterfaceTests.EchoTPM

    let tpm = EchoTPM()
    let crb: TPMCommandResponseBuffer
    static let startup = TPMInterfaceTests.startup
    // TPM2_GetRandom of 8 bytes.
    static let getRandom = Data([0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x7B, 0, 8])

    init() {
        crb = TPMCommandResponseBuffer(tpm: tpm)
    }

    func register(_ offset: UInt64) -> UInt64 {
        crb.read(at: offset, width: 4)
    }

    func set(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
        crb.write(value, at: offset, width: width)
    }

    // Granted and ready, as Linux's crb_request_locality and crb_cmd_ready leave it.
    func ready() {
        set(0x08, 1)
        set(0x40, 1)
    }

    func start() {
        set(0x4C, 1)
    }

    func waitForCompletion() async throws {
        try await eventually("Start stayed set", every: .milliseconds(5)) { register(0x4C) & 1 == 0 }
    }

    func writeBytes(_ bytes: Data, at offset: Int = 0x80) {
        for (index, byte) in bytes.enumerated() {
            set(UInt64(offset + index), UInt64(byte), width: 1)
        }
    }

    // memcpy_toio on arm64: 8 bytes at a time, then single bytes.
    func writeAsLinux(_ command: Data) {
        let bytes = [UInt8](command)
        var offset = 0
        while offset + 8 <= bytes.count {
            let value = bytes[offset..<offset + 8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            set(UInt64(0x80 + offset), value, width: 8)
            offset += 8
        }
        writeBytes(Data(bytes[offset...]), at: 0x80 + offset)
    }

    // crb_recv: the first 8 bytes, then the rest of the size in the header.
    func readAsLinux() -> Data {
        var response = Data(AML.bytes(crb.read(at: 0x80, width: 8)))
        let size = response[2..<6].reduce(0) { $0 << 8 | Int($1) }
        var offset = 8
        while offset + 8 <= size {
            response.append(contentsOf: AML.bytes(crb.read(at: UInt64(0x80 + offset), width: 8)))
            offset += 8
        }
        while offset < size {
            response.append(UInt8(crb.read(at: UInt64(0x80 + offset), width: 1)))
            offset += 1
        }
        return response
    }

    func buffer() -> Data {
        Data((0..<0xF80).map { UInt8(crb.read(at: UInt64(0x80 + $0), width: 1)) })
    }

    @Test func describesACRBInterfaceForTPM2() {
        #expect(register(0x30) == 0x0002_5811, "a CRB of locality 0, with 64-byte transfers and the selector on CRB")
        #expect(register(0x34) == 0x0001_1014)
        #expect(crb.read(at: 0x30, width: 8) == 0x0001_1014_0002_5811)
        #expect(crb.read(at: 0x00, width: 1) == 0x81, "valid, not assigned")
        #expect(register(0x0C) == 0, "not granted")
        #expect(register(0x44) == 2, "idle")
        #expect(register(0x58) == 0xF80)
        #expect(register(0x5C) == 0x0C00_0080)
        #expect(register(0x60) == 0)
        #expect(register(0x64) == 0xF80)
        #expect(crb.read(at: 0x68, width: 8) == 0x0C00_0080)
        for offset: UInt64 in [0x38, 0x3C, 0x50, 0x54, 0x70, 0x78] {
            #expect(register(offset) == 0, "\(offset)")
        }
        set(0x50, 0xF)
        #expect(register(0x50) == 0, "the interrupt's registers wait for the locality")
        #expect(crb.size == 0x1000 && crb.base == 0x0C00_0000)
    }

    @Test func runsACommandAsLinuxSendsIt() async throws {
        tpm.delay.withLock { $0 = .milliseconds(100) }
        set(0x08, 1)
        #expect(register(0x00) == 0x83, "assigned")
        #expect(register(0x0C) == 1, "granted")
        set(0x40, 1)
        #expect(register(0x40) == 0, "cmdReady done")
        #expect(register(0x44) == 0, "ready")
        set(0x48, 0)
        writeAsLinux(Self.startup)
        start()
        #expect(register(0x4C) == 1, "running")
        try await waitForCompletion()
        #expect(register(0x4C) == 0)
        #expect(readAsLinux() == Self.startup)
        set(0x40, 2)
        #expect(register(0x44) == 2, "idle")
        set(0x08, 2)
        #expect(register(0x00) == 0x81, "relinquished")
        #expect(tpm.localities.withLock { $0 } == [0])
        #expect(tpm.commands.withLock { $0 } == [Self.startup], "the header's 12 bytes")
    }

    @Test func runsACommandAsEDK2SendsIt() async throws {
        set(0x08, 1)
        #expect(register(0x0C) & 1 == 1)
        #expect(register(0x44) & 2 == 2, "idle before the command")
        set(0x40, 1)
        #expect(register(0x40) == 0 && register(0x44) & 2 == 0)
        writeBytes(Self.startup)
        set(0x60, 0)
        set(0x5C, 0x0C00_0080)
        set(0x58, 0xF80)
        set(0x68, 0x0C00_0080, width: 8)
        set(0x64, 0xF80)
        #expect(register(0x58) == 0xF80 && register(0x5C) == 0x0C00_0080 && register(0x60) == 0)
        #expect(register(0x64) == 0xF80 && crb.read(at: 0x68, width: 8) == 0x0C00_0080)
        start()
        try await waitForCompletion()
        let header = Data((0..<10).map { UInt8(crb.read(at: UInt64(0x80 + $0), width: 1)) })
        let size = header[2..<6].reduce(0) { $0 << 8 | Int($1) }
        let rest = Data((10..<size).map { UInt8(crb.read(at: UInt64(0x80 + $0), width: 1)) })
        #expect(header + rest == Self.startup)
        set(0x40, 2)
        #expect(register(0x44) & 2 == 2, "idle")
    }

    @Test func startsOnlyFromTheGrantedLocality() {
        set(0x40, 1)
        writeBytes(Self.startup)
        start()
        #expect(register(0x4C) == 0)
        set(0x08, 1)
        set(0x08, 2)
        start()
        #expect(register(0x4C) == 0)
        crb.drain()
        #expect(tpm.commands.withLock { $0 }.isEmpty)
    }

    @Test func takesTheCommandsSizeFromItsHeader() async throws {
        ready()
        writeBytes(Data([0x80, 0x01, 0xFF, 0xFF, 0xFF, 0xFF]))
        start()
        try await waitForCompletion()
        #expect(tpm.commands.withLock { $0.last?.count } == 0xF80, "at most the buffer")

        writeBytes(Data([0x80, 0x01, 0, 0, 0, 2]))
        start()
        try await waitForCompletion()
        #expect(tpm.commands.withLock { $0.last?.count } == 10, "at least a header")

        tpm.response.withLock { $0 = Data(repeating: 0xAB, count: 0xF80) }
        writeAsLinux(Self.startup)
        start()
        try await waitForCompletion()
        #expect(buffer() == Data(repeating: 0xAB, count: 0xF80), "a response that fills the buffer")

        tpm.response.withLock { $0 = Data(repeating: 0xAB, count: 5000) }
        writeAsLinux(Self.startup)
        start()
        try await waitForCompletion()
        #expect(
            buffer() == TPM.failureResponse + Data(count: 0xF80 - TPM.failureResponse.count),
            "TPM_RC_FAILURE, then zeros")
    }

    @Test func cancelsTheCommandInFlight() async throws {
        tpm.delay.withLock { $0 = .milliseconds(200) }
        ready()
        writeAsLinux(Self.startup)
        start()
        set(0x48, 1)
        set(0x48, 1)
        set(0x49, 0xFF, width: 1)
        #expect(tpm.cancels.withLock { $0 } == 1)
        #expect(register(0x48) == 1, "only a write to its first byte changes Cancel")
        set(0x48, 0)
        #expect(register(0x48) == 0)
        try await waitForCompletion()
        set(0x48, 1)
        #expect(tpm.cancels.withLock { $0 } == 1, "no command to cancel")
        #expect(register(0x48) == 1)
    }

    @Test func ignoresAStartWhileACommandRuns() {
        tpm.delay.withLock { $0 = .milliseconds(200) }
        ready()
        writeAsLinux(Self.startup)
        start()
        start()
        crb.drain()
        #expect(tpm.commands.withLock { $0 } == [Self.startup])
        #expect(register(0x4C) == 0)
        #expect(readAsLinux() == Self.startup)
    }

    @Test func keepsTheBufferWhileACommandRuns() async throws {
        tpm.delay.withLock { $0 = .milliseconds(200) }
        ready()
        writeAsLinux(Self.startup)
        start()
        writeBytes(Data(repeating: 0xFF, count: 16))
        set(0x80, UInt64.max, width: 8)
        try await waitForCompletion()
        #expect(readAsLinux() == Self.startup)
        #expect(tpm.commands.withLock { $0 } == [Self.startup])
    }

    // The machine restarts the TPM itself, since its state may be damaged (ADR-0051).
    @Test func restartsTheTPMOnlyWhenAsked() throws {
        ready()
        writeBytes(Self.startup)
        set(0x48, 1)
        crb.reset()
        #expect(register(0x00) == 0x81 && register(0x0C) == 0, "not granted")
        #expect(register(0x44) == 2, "idle")
        #expect(register(0x48) == 0 && register(0x4C) == 0)
        #expect(buffer() == Data(count: 0xF80))
        #expect(tpm.restarts.withLock { $0 } == 0)
        try crb.restartTPM()
        #expect(tpm.restarts.withLock { $0 } == 1)
        tpm.isDamaged.withLock { $0 = true }
        #expect(throws: EchoTPM.Damaged.self) { try crb.restartTPM() }
        crb.stop()
        #expect(tpm.stops.withLock { $0 } == 1)
    }

    @Test func dropsAResponseAfterAReset() {
        tpm.delay.withLock { $0 = .milliseconds(200) }
        ready()
        writeAsLinux(Self.startup)
        start()
        crb.reset()
        crb.drain()
        #expect(tpm.commands.withLock { $0 } == [Self.startup])
        #expect(register(0x4C) == 0)
        #expect(buffer() == Data(count: 0xF80))
    }

    @Test func answersTheCommandStartedAfterAReset() {
        tpm.delay.withLock { $0 = .milliseconds(200) }
        ready()
        writeAsLinux(Self.startup)
        start()
        crb.reset()
        ready()
        writeAsLinux(Self.getRandom)
        start()
        crb.drain()
        #expect(tpm.commands.withLock { $0 } == [Self.startup, Self.getRandom])
        #expect(register(0x4C) == 0)
        #expect(buffer() == Self.getRandom + Data(count: 0xF80 - Self.getRandom.count))
    }

    // A snapshot waits for the command in flight.
    @Test func drainsTheCommandInFlight() {
        tpm.delay.withLock { $0 = .milliseconds(200) }
        ready()
        writeAsLinux(Self.startup)
        start()
        #expect(crb.isExecuting)
        crb.drain()
        #expect(!crb.isExecuting)
        #expect(register(0x4C) == 0)
        #expect(readAsLinux() == Self.startup)
    }

    @Test func servesEveryWidth() async throws {
        let identifier: [UInt8] = [0x11, 0x58, 0x02, 0x00, 0x14, 0x10, 0x01, 0x00] + [UInt8](repeating: 0, count: 8)
        let pattern = (0..<16).map { UInt8(0xA0 + $0) }
        writeBytes(Data(pattern))
        for (base, bytes) in [(0x30, identifier), (0x80, pattern)] {
            for start in 0..<3 {
                for width in [1, 2, 4, 8] {
                    let expected = bytes[start..<start + width].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                    #expect(crb.read(at: UInt64(base + start), width: width) == expected, "\(base + start), \(width)")
                }
            }
        }
        #expect(crb.read(at: 0xFFC, width: 8) == 0, "nothing past the page")

        set(0x08, 1)
        set(0x40, 1, width: 1)
        #expect(register(0x44) == 0, "a byte of 1 is cmdReady")
        writeAsLinux(Self.startup)
        set(0x48, 1 << 32, width: 8)
        #expect(register(0x48) == 0)
        try await waitForCompletion()
        #expect(tpm.commands.withLock { $0 } == [Self.startup], "Start in the upper half")
    }

    @Test func followsTheGuest() {
        #expect(TPMInterfaceKind(guestSystem: .windows) == .fifo)
        #expect(TPMInterfaceKind(guestSystem: .linux) == .commandResponseBuffer)
        #expect(TPMInterfaceKind(guestSystem: nil) == .commandResponseBuffer)
        let fifo = TPMInterfaceKind.fifo
        #expect(fifo.size == 0x5000 && fifo.startMethod == 6 && fifo.controlArea == 0 && fifo.bufferSize == 4096)
        let buffer = TPMInterfaceKind.commandResponseBuffer
        #expect(buffer.size == 0x1000 && buffer.startMethod == 7 && buffer.controlArea == 0x0C00_0040)
        #expect(buffer.bufferSize == 3968)
        #expect(fifo.makeDevice(tpm: tpm) is TPMInterface)
        #expect(buffer.makeDevice(tpm: tpm) is TPMCommandResponseBuffer)
        #expect(fifo.makeDevice(tpm: tpm).kind == .fifo && buffer.makeDevice(tpm: tpm).kind == buffer)
    }
}
