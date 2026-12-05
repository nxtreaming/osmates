import Foundation
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Drives the FIFO interface as EDK2's Tpm2DeviceLibDTpm and Linux's tpm_tis do, with a TPM that echoes commands.
@Suite struct TPMInterfaceTests {
    final class EchoTPM: TrustedPlatformModule {
        struct Damaged: Error {}

        let bufferSize = 4096
        let localities = Mutex<[UInt8]>([])
        let commands = Mutex<[Data]>([])
        // What it answers instead of the command.
        let response = Mutex<Data?>(nil)
        let cancels = Mutex(0)
        let restarts = Mutex(0)
        let stops = Mutex(0)
        let isDamaged = Mutex(false)
        let delay = Mutex(Duration.zero)

        func execute(_ command: Data, locality: UInt8) -> Data {
            Thread.sleep(forTimeInterval: delay.withLock { $0 } / .seconds(1))
            localities.withLock { $0.append(locality) }
            commands.withLock { $0.append(command) }
            return response.withLock { $0 } ?? command
        }

        func cancel() {
            cancels.withLock { $0 += 1 }
        }

        func volatileState() -> Data {
            Data([0x76, 0x6F, 0x6C])
        }

        func restart() throws {
            restarts.withLock { $0 += 1 }
            if isDamaged.withLock({ $0 }) { throw Damaged() }
        }

        func stop() {
            stops.withLock { $0 += 1 }
        }
    }

    let tpm = EchoTPM()
    let interface: TPMInterface
    // TPM2_Startup(TPM_SU_CLEAR).
    static let startup = Data([0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x44, 0, 0])

    init() {
        interface = TPMInterface(tpm: tpm)
    }

    func status(_ locality: UInt64 = 0) -> UInt64 {
        interface.read(at: locality << 12 | 0x18, width: 4)
    }

    func waitForResponse() async throws {
        try await eventually("no data available", every: .milliseconds(5)) { status() & 1 << 4 != 0 }
    }

    @Test func describesAFIFOInterfaceForTPM2() {
        #expect(interface.read(at: 0x30, width: 4) & 0xF == 0, "a FIFO interface")
        #expect(interface.read(at: 0x30, width: 4) & 1 << 13 != 0, "that supports FIFO")
        #expect(interface.read(at: 0x14, width: 4) >> 28 & 0b111 == 3, "for TPM 2.0")
        #expect(interface.read(at: 0xF00, width: 4) == 0x0001_1014)
        #expect(interface.read(at: 0x00, width: 1) == 0x81, "valid, nobody active")
    }

    @Test func runsACommandInTheActiveLocality() async throws {
        interface.write(1 << 1, at: 0x00, width: 1)
        #expect(interface.read(at: 0x00, width: 1) & 1 << 5 != 0, "locality 0 is active")
        #expect(interface.read(at: 0x1000 | 0x18, width: 4) == 0xFFFF_FFFF, "locality 1 is not")

        interface.write(1 << 6, at: 0x18, width: 1)
        #expect(status() & 1 << 6 != 0, "ready")
        #expect(status() >> 8 & 0xFFFF == 4096)
        #expect(interface.read(at: 0x19, width: 1) == 0xFF, "a byte of the burst count says at most 255")

        for byte in Self.startup {
            interface.write(UInt64(byte), at: 0x24, width: 1)
        }
        #expect(status() & (1 << 7 | 1 << 3) == 1 << 7, "valid, expecting nothing more")
        interface.write(1 << 5, at: 0x18, width: 1)
        try await waitForResponse()
        #expect(status() & (1 << 7 | 1 << 4) == 1 << 7 | 1 << 4, "a response")
        #expect(status() >> 8 & 0xFFFF == 12)

        var response = Data()
        for _ in 0..<3 {
            response.append(contentsOf: AML.bytes(UInt32(interface.read(at: 0x24, width: 4))))
        }
        #expect(response == Self.startup)
        #expect(status() & 1 << 4 == 0, "read whole")
        #expect(tpm.localities.withLock { $0 } == [0])

        interface.write(1 << 6, at: 0x18, width: 1)
        #expect(status() & 1 << 6 != 0, "ready for the next")
    }

    @Test func abandonsACommandWhenTheDriverStartsOver() {
        interface.write(1 << 1, at: 0x00, width: 1)
        interface.write(1 << 6, at: 0x18, width: 1)
        interface.write(0x0001_8080, at: 0x24, width: 4)
        #expect(status() & 1 << 3 != 0, "expecting the rest")
        interface.write(1 << 6, at: 0x18, width: 1)
        #expect(status() & (1 << 6 | 1 << 3) == 1 << 6, "ready again, expecting nothing")
    }

    @Test func handsTheTPMToTheLocalityThatAsked() {
        interface.write(1 << 1, at: 0x00, width: 1)
        interface.write(1 << 1, at: 0x3000, width: 1)
        #expect(interface.read(at: 0x00, width: 1) & 1 << 2 != 0, "locality 3 is waiting")
        interface.write(1 << 5, at: 0x00, width: 1)
        #expect(interface.read(at: 0x3000, width: 1) & 1 << 5 != 0, "locality 3 is active")
        interface.write(1 << 3, at: 0x4000, width: 1)
        #expect(interface.read(at: 0x4000, width: 1) & 1 << 5 != 0, "locality 4 seized it")
        #expect(interface.read(at: 0x3000, width: 1) & 1 << 4 != 0, "and locality 3 knows")
    }

    // The machine restarts the TPM itself, since its state may be damaged (ADR-0051).
    @Test func restartsTheTPMOnlyWhenAsked() throws {
        interface.write(1 << 1, at: 0x00, width: 1)
        interface.reset()
        #expect(interface.read(at: 0x00, width: 1) == 0x81, "nobody active")
        #expect(tpm.restarts.withLock { $0 } == 0)
        try interface.restartTPM()
        #expect(tpm.restarts.withLock { $0 } == 1)
        tpm.isDamaged.withLock { $0 = true }
        #expect(throws: EchoTPM.Damaged.self) { try interface.restartTPM() }
        interface.stop()
        #expect(tpm.stops.withLock { $0 } == 1)
    }

    // A snapshot waits for the command in flight.
    @Test(.timeLimit(.minutes(1))) func drainsTheCommandInFlight() {
        tpm.delay.withLock { $0 = .milliseconds(200) }
        interface.write(1 << 1, at: 0x00, width: 1)
        interface.write(1 << 6, at: 0x18, width: 1)
        for byte in Self.startup {
            interface.write(UInt64(byte), at: 0x24, width: 1)
        }
        interface.write(1 << 5, at: 0x18, width: 1)
        #expect(interface.isExecuting)
        interface.drain()
        #expect(!interface.isExecuting)
        #expect(tpm.localities.withLock { $0 } == [0])
        #expect(status() & 1 << 4 != 0, "the response waits for the driver")
    }
}
