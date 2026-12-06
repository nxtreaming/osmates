import Foundation
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The TPM's one interrupt on its SPI, as tpm.sys and Linux's tpm_tis drive the FIFO's and a driver of PTP's CRB would
// drive the CRB's (PTP 6.6).
@Suite(.timeLimit(.minutes(1))) struct TPMInterruptTests {
    typealias EchoTPM = TPMInterfaceTests.EchoTPM

    final class Line: Sendable {
        let levels = Mutex<[Bool]>([])
        let notices = Mutex<[String]>([])

        var level: Bool { levels.withLock { $0.last ?? false } }
    }

    let tpm = EchoTPM()
    let line = Line()
    let fifo: TPMInterface
    let crb: TPMCommandResponseBuffer
    static let startup = TPMInterfaceTests.startup

    init() {
        let line = line
        fifo = TPMInterface(
            tpm: tpm, interruptLine: { level in line.levels.withLock { $0.append(level) } },
            notice: { text in line.notices.withLock { $0.append(text) } })
        crb = TPMCommandResponseBuffer(
            tpm: tpm, interruptLine: { level in line.levels.withLock { $0.append(level) } },
            notice: { text in line.notices.withLock { $0.append(text) } })
    }

    // MARK: - FIFO

    func fifoRegister(_ offset: UInt64, locality: UInt64 = 0) -> UInt64 {
        fifo.read(at: locality << 12 | offset, width: 4)
    }

    func setFIFO(_ offset: UInt64, _ value: UInt64, locality: UInt64 = 0, width: Int = 4) {
        fifo.write(value, at: locality << 12 | offset, width: width)
    }

    func waitForResponse() async throws {
        try await eventually("no data available", every: .milliseconds(5)) { fifoRegister(0x18) & 1 << 4 != 0 }
    }

    // Locality 0 active, the interrupt on for `causes`.
    func enableFIFO(_ causes: UInt64) {
        setFIFO(0x00, 1 << 1, width: 1)
        setFIFO(0x08, 1 << 31 | causes)
    }

    func sendToFIFO(_ command: Data) {
        setFIFO(0x18, 1 << 6, width: 1)
        for byte in command {
            setFIFO(0x24, UInt64(byte), width: 1)
        }
        setFIFO(0x18, 1 << 5, width: 1)
    }

    @Test func describesTheFIFOsInterrupt() {
        #expect(fifoRegister(0x14) == 0x3000_069F, "TPM 2.0's FIFO, 64-byte transfers, every cause and both levels")
        for locality: UInt64 in 0..<5 {
            #expect(fifoRegister(0x08, locality: locality) == 0x08, "off, low level, in locality \(locality)")
            #expect(fifoRegister(0x0C, locality: locality) == 0)
            #expect(fifoRegister(0x10, locality: locality) == 0)
        }
        #expect(fifo.read(at: 0x0C, width: 1) == 0)
        #expect(line.levels.withLock { $0 }.isEmpty)
    }

    @Test func raisesDataAvailableWhenTheResponseIsReady() async throws {
        enableFIFO(1 << 0)
        #expect(fifoRegister(0x08) == 0x8000_0001, "high level, as the whole register was written")
        sendToFIFO(Self.startup)
        try await waitForResponse()
        fifo.drain()
        #expect(line.levels.withLock { $0 } == [true])
        #expect(fifoRegister(0x10) == 1, "dataAvailIntOccured")
        #expect(fifoRegister(0x10, locality: 3) == 1, "in every locality")
        setFIFO(0x10, 1)
        #expect(line.levels.withLock { $0 } == [true, false], "TPM_EOI")
        #expect(fifoRegister(0x10) == 0)
    }

    // Each write the FIFO takes, and the read of the response's last byte, makes stsValid valid again.
    @Test func raisesCommandReadyAndStatusValid() async throws {
        enableFIFO(1 << 7 | 1 << 1)
        setFIFO(0x18, 1 << 6, width: 1)
        #expect(fifoRegister(0x10) == 1 << 7, "commandReadyIntOccured")
        setFIFO(0x10, 1 << 7)
        setFIFO(0x18, 1 << 6, width: 1)
        #expect(fifoRegister(0x10) == 0, "already ready")

        setFIFO(0x24, UInt64(Self.startup[0]), width: 1)
        #expect(fifoRegister(0x10) == 1 << 1, "stsValidIntOccured")
        setFIFO(0x10, 1 << 1)
        for byte in Self.startup.dropFirst() {
            setFIFO(0x24, UInt64(byte), width: 1)
            #expect(fifoRegister(0x10) == 1 << 1)
            setFIFO(0x10, 1 << 1)
        }
        setFIFO(0x18, 1 << 5, width: 1)
        try await waitForResponse()
        #expect(fifoRegister(0x10) == 0, "data available is off")
        for _ in 0..<11 {
            _ = fifo.read(at: 0x24, width: 1)
            #expect(fifoRegister(0x10) == 0, "more to read")
        }
        _ = fifo.read(at: 0x24, width: 1)
        #expect(fifoRegister(0x10) == 1 << 1, "the last byte")
        setFIFO(0x10, 1 << 1)
        #expect(!line.level)
    }

    @Test func raisesDataAvailableAgainForAResponseRetry() async throws {
        enableFIFO(1 << 0)
        sendToFIFO(Self.startup)
        try await waitForResponse()
        setFIFO(0x10, 1)
        for _ in 0..<3 { _ = fifo.read(at: 0x24, width: 4) }
        setFIFO(0x18, 1 << 1, width: 1)
        #expect(fifoRegister(0x10) == 1, "the response from its first byte")
        setFIFO(0x10, 1)
        setFIFO(0x18, 1 << 1, width: 1)
        #expect(fifoRegister(0x10) == 0, "dataAvail was already set")
    }

    // A grant at once is no locality change; one that waited for another locality is.
    @Test func raisesALocalityChangeForARequestThatWaited() {
        setFIFO(0x00, 1 << 1, width: 1)
        setFIFO(0x08, 1 << 31 | 1 << 2)
        #expect(fifoRegister(0x10) == 0)
        setFIFO(0x00, 1 << 1, locality: 3, width: 1)
        #expect(fifoRegister(0x10) == 0, "locality 3 waits")
        setFIFO(0x00, 1 << 5, width: 1)
        #expect(fifo.read(at: 0x3000, width: 1) & 1 << 5 != 0, "locality 3 is active")
        #expect(fifoRegister(0x10) == 1 << 2, "localityChangeIntOccured")
        #expect(line.level)
        setFIFO(0x10, 1 << 2)
        #expect(line.level, "only the active locality acknowledges")
        setFIFO(0x10, 1 << 2, locality: 3)
        #expect(!line.level)
        setFIFO(0x00, 1 << 5, locality: 3, width: 1)
        setFIFO(0x00, 1 << 3, locality: 4, width: 1)
        #expect(fifoRegister(0x10) == 0, "nobody had the TPM, nor waited for it")
    }

    @Test func takesItsRegistersFromTheActiveLocalityOnly() {
        setFIFO(0x08, 1 << 31 | 0x87)
        setFIFO(0x0C, 5, width: 1)
        #expect(fifoRegister(0x08) == 0x08 && fifoRegister(0x0C) == 0, "nobody active")
        setFIFO(0x00, 1 << 1, width: 1)
        setFIFO(0x08, 1 << 31 | 0x87, locality: 2)
        #expect(fifoRegister(0x08) == 0x08, "locality 2 is not active")
        setFIFO(0x08, 1 << 31 | 0x87)
        setFIFO(0x0C, 0x2A, width: 1)
        #expect(fifoRegister(0x08, locality: 2) == 0x8000_0087 && fifoRegister(0x0C, locality: 4) == 0x0A)
        #expect(
            line.notices.withLock { $0 } == [
                "The TPM ignored the guest's write of its interrupt's registers from locality 0, which does not have "
                    + "the TPM",
                "The guest turned on the TPM's interrupt for data available, status valid, locality change and command "
                    + "ready",
            ], "an ignored write once")
    }

    // typePolarity takes a level, high or low, never an edge; reserved bits read 0.
    @Test func keepsALevelsPolarity() {
        setFIFO(0x00, 1 << 1, width: 1)
        setFIFO(0x08, 0)
        #expect(fifoRegister(0x08) == 0, "high level")
        setFIFO(0x08, 0b10 << 3 | 1)
        #expect(fifoRegister(0x08) == 1, "a rising edge is not taken")
        setFIFO(0x08, 0x7FFF_FF6F)
        #expect(fifoRegister(0x08) == 0x0F, "low level, three causes, no reserved bits")
        setFIFO(0x08, 0b11 << 3 | 0b111)
        #expect(fifoRegister(0x08) == 0x0F, "nor a falling one")
        setFIFO(0x0B, 0x80, width: 1)
        #expect(fifoRegister(0x08) == 0x8000_000F, "a byte of globalIntEnable")
        fifo.write(0x0000_0006_0000_0000, at: 0x08, width: 8)
        #expect(fifoRegister(0x08) == 0 && fifoRegister(0x0C) == 6, "TPM_INT_ENABLE and TPM_INT_VECTOR at once")
        #expect(fifo.read(at: 0x08, width: 8) == 0x0000_0006_0000_0000)
    }

    // The line stays up while an enabled bit is set, so a TPM_EOI of one cause leaves the other's interrupt.
    @Test func holdsTheLineUntilEveryEnabledCauseIsAcknowledged() async throws {
        enableFIFO(1 << 0 | 1 << 7)
        sendToFIFO(Self.startup)
        try await waitForResponse()
        fifo.drain()
        #expect(fifoRegister(0x10) == 1 << 7 | 1)
        setFIFO(0x10, 1 << 7)
        #expect(line.levels.withLock { $0 } == [true], "dataAvailIntOccured is still set")
        setFIFO(0x08, 1 << 31)
        #expect(line.levels.withLock { $0 } == [true, false], "masked")
        setFIFO(0x08, 1 << 31 | 1)
        #expect(line.levels.withLock { $0 } == [true, false, true])
        setFIFO(0x08, 1)
        #expect(!line.level, "globalIntEnable off")
        #expect(fifoRegister(0x10) == 1, "the status stays")
        setFIFO(0x10, 0)
        #expect(fifoRegister(0x10) == 1, "a 0 changes nothing")
    }

    @Test func setsNothingForACauseThatIsOff() async throws {
        setFIFO(0x00, 1 << 1, width: 1)
        setFIFO(0x08, 0x87)
        sendToFIFO(Self.startup)
        try await waitForResponse()
        fifo.drain()
        #expect(fifoRegister(0x10) == 0, "globalIntEnable off")
        setFIFO(0x08, 1 << 31 | 1 << 2)
        setFIFO(0x18, 1 << 6, width: 1)
        #expect(fifoRegister(0x10) == 0, "commandReady is off")
        #expect(line.levels.withLock { $0 }.isEmpty)
    }

    @Test func dropsTheLineAtAReset() async throws {
        enableFIFO(1 << 0)
        sendToFIFO(Self.startup)
        try await waitForResponse()
        fifo.drain()
        fifo.reset()
        #expect(line.levels.withLock { $0 } == [true, false])
        #expect(fifoRegister(0x08) == 0x08 && fifoRegister(0x10) == 0)
    }

    // The worker's log says when the guest uses the interrupt.
    @Test func logsTheInterruptsUse() async throws {
        enableFIFO(1 << 0 | 1 << 7)
        for _ in 0..<2 {
            sendToFIFO(Self.startup)
            try await waitForResponse()
            fifo.drain()
            setFIFO(0x10, 0x81)
        }
        fifo.stop()
        fifo.stop()
        #expect(
            line.notices.withLock { $0 } == [
                "The guest turned on the TPM's interrupt for data available and command ready",
                "The TPM raised its interrupt for command ready, its first since the machine started or reset",
                "The TPM raised its interrupt 2 times since the guest turned it on",
            ])
    }

    // MARK: - CRB

    func crbRegister(_ offset: UInt64) -> UInt64 {
        crb.read(at: offset, width: 4)
    }

    func setCRB(_ offset: UInt64, _ value: UInt64, width: Int = 4) {
        crb.write(value, at: offset, width: width)
    }

    func sendToCRB(_ command: Data) async throws {
        for (index, byte) in command.enumerated() {
            setCRB(UInt64(0x80 + index), UInt64(byte), width: 1)
        }
        setCRB(0x4C, 1)
        for _ in 0..<400 where crbRegister(0x4C) & 1 != 0 {
            try await Task.sleep(for: .milliseconds(5))
        }
    }

    @Test func raisesTheCRBsStartWhenTheResponseIsInTheBuffer() async throws {
        setCRB(0x08, 1)
        setCRB(0x50, 1 << 31 | 1)
        #expect(crbRegister(0x50) == 0x8000_0001)
        setCRB(0x40, 1)
        #expect(crbRegister(0x54) == 0, "cmdReady is off")
        try await sendToCRB(Self.startup)
        crb.drain()
        #expect(crbRegister(0x54) == 1, "startInt")
        #expect(line.levels.withLock { $0 } == [true])
        setCRB(0x54, 1)
        #expect(line.levels.withLock { $0 } == [true, false])
        #expect(crbRegister(0x54) == 0)
    }

    @Test func raisesTheCRBsCommandReady() {
        setCRB(0x08, 1)
        setCRB(0x50, 1 << 31 | 1 << 1)
        setCRB(0x40, 1)
        #expect(crbRegister(0x54) == 1 << 1, "cmdReadyInt")
        #expect(line.level)
        setCRB(0x55, 0xFF, width: 1)
        #expect(line.level, "a byte past the causes")
        setCRB(0x54, 1 << 1, width: 1)
        #expect(!line.level)
        setCRB(0x40, 2)
        #expect(crbRegister(0x54) == 0, "goIdle is no cause")
    }

    // Writes come from the granted locality; reserved bits read 0 (PTP 6.6.2, 7.2).
    @Test func takesTheCRBsRegistersWhileGranted() {
        setCRB(0x50, 1 << 31 | 0xF)
        #expect(crbRegister(0x50) == 0, "not granted")
        setCRB(0x08, 1)
        setCRB(0x50, 0xFFFF_FFFF)
        #expect(crbRegister(0x50) == 0x8000_000F)
        setCRB(0x50, 0, width: 1)
        #expect(crbRegister(0x50) == 0x8000_0000, "one byte")
        #expect(crb.read(at: 0x50, width: 8) == 0x8000_0000)
        #expect(
            line.notices.withLock { $0 } == [
                "The TPM ignored the guest's write of its interrupt's registers while locality 0 is not granted",
                "The guest turned on the TPM's interrupt for response available, command ready, establishment clear "
                    + "and locality change",
            ])
    }

    @Test func dropsTheCRBsLineAtAReset() async throws {
        setCRB(0x08, 1)
        setCRB(0x50, 1 << 31 | 1)
        setCRB(0x40, 1)
        try await sendToCRB(Self.startup)
        crb.drain()
        crb.reset()
        #expect(line.levels.withLock { $0 } == [true, false])
        #expect(crbRegister(0x50) == 0 && crbRegister(0x54) == 0)
    }

    // MARK: - Saved state

    @Test func restoresTheFIFOsInterruptAtItsLevel() async throws {
        enableFIFO(1 << 0)
        setFIFO(0x0C, 7, width: 1)
        sendToFIFO(Self.startup)
        try await waitForResponse()
        fifo.drain()
        let restoredLine = Line()
        let restored = TPMInterface(tpm: EchoTPM()) { level in restoredLine.levels.withLock { $0.append(level) } }
        try restored.restore(fifo.capture())
        #expect(restoredLine.levels.withLock { $0 } == [true], "the GIC hears the level again")
        #expect(restored.read(at: 0x08, width: 4) == 0x8000_0001)
        #expect(restored.read(at: 0x0C, width: 4) == 7 && restored.read(at: 0x10, width: 4) == 1)
    }

    @Test func refusesAFIFOInterruptItCannotHave() throws {
        guard case .tpm(let saved) = try fifo.capture() else {
            Issue.record("not the FIFO's state")
            return
        }
        let changes: [(inout TPMInterface.SavedState) -> Void] = [
            { $0.interruptEnable = 0b10 << 3 }, { $0.interruptEnable |= 1 << 8 }, { $0.interruptStatus = 1 << 3 },
            { $0.interruptVector = 0x10 },
        ]
        for change in changes {
            var state = saved
            change(&state)
            #expect(throws: HypervisorError.self) { try TPMInterface(tpm: EchoTPM()).restore(.tpm(state)) }
        }
    }

    @Test func restoresTheCRBsInterruptAtItsLevel() throws {
        setCRB(0x08, 1)
        setCRB(0x50, 1 << 31 | 1 << 1)
        setCRB(0x40, 1)
        let restoredLine = Line()
        let restored = TPMCommandResponseBuffer(tpm: EchoTPM()) { level in
            restoredLine.levels.withLock { $0.append(level) }
        }
        try restored.restore(crb.capture())
        #expect(restoredLine.levels.withLock { $0 } == [true])
        #expect(restored.read(at: 0x50, width: 4) == 0x8000_0002 && restored.read(at: 0x54, width: 4) == 2)
    }

    @Test func refusesACRBInterruptItCannotHave() throws {
        guard case .tpmCRB(let saved) = try crb.capture() else {
            Issue.record("not the CRB's state")
            return
        }
        let changes: [(inout TPMCommandResponseBuffer.SavedState) -> Void] = [
            { $0.interruptEnable = 1 << 4 }, { $0.interruptStatus = 1 << 31 }, { $0.interruptStatus = 1 << 4 },
        ]
        for change in changes {
            var state = saved
            change(&state)
            #expect(throws: HypervisorError.self) {
                try TPMCommandResponseBuffer(tpm: EchoTPM()).restore(.tpmCRB(state))
            }
        }
    }
}
