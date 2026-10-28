import Foundation
import OSMatesTesting
import Synchronization

@testable import OSMatesHypervisor

// The TPM's interfaces as a guest reaches them, with a stand-in TPM: `tpm-crb` for the command response buffer, whose
// operations each wait for the command they started, so an input runs the same each time; `tpm-fifo` for the FIFO in
// every locality.
enum TPMFuzz {
    enum Operation: Int, CaseIterable {
        case read, write, buffer, locality, start, cancel, reset, answer, roundTrip
    }

    // TPM2_Startup(TPM_SU_CLEAR).
    static let startup: [UInt8] = [0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x44, 0, 0]

    // Its responses' headers give their size, as libtpms' do; an answer shorter than a header has none.
    final class StandIn: TrustedPlatformModule {
        let bufferSize = 4096
        // The length of a fixed answer, or nil to echo.
        let answer = Mutex<Int?>(nil)
        let executed = Mutex(0)

        func execute(_ command: Data, locality: UInt8) -> Data {
            executed.withLock { $0 += 1 }
            var response = answer.withLock { $0 }.map { Data(repeating: 0xA5, count: $0) } ?? command
            if response.count >= 6 {
                withUnsafeBytes(of: UInt32(response.count).bigEndian) { response.replaceSubrange(2..<6, with: $0) }
            }
            return response
        }

        func volatileState() -> Data { Data([0x76, 0x6F, 0x6C]) }
        func cancel() {}
        func restart() throws {}
        func stop() {}
    }

    static let commandResponseBuffer = FuzzTarget(
        name: "tpm-crb", maximumSize: 8192,
        words: [0x08, 0x40, 0x44, 0x48, 0x4C, 0x80, 0xF80, 0xFFF, 0x1000, 0x0C00_0080], tokens: [startup],
        seeds: seeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let tpm = StandIn()
        var crb = TPMCommandResponseBuffer(tpm: tpm)
        while !input.isExhausted {
            switch Operation.allCases[input.choice(Operation.allCases.count)] {
            case .read:
                let offset = UInt64(input.integer(UInt16.self) % 0x1000)
                _ = crb.read(at: offset, width: PlatformDeviceFuzz.width(&input))
            case .write:
                let value = input.integer(UInt64.self)
                let offset = UInt64(input.integer(UInt16.self) % 0x1000)
                crb.write(value, at: offset, width: PlatformDeviceFuzz.width(&input))
            case .buffer:
                let offset = 0x80 + Int(input.integer(UInt16.self) % 0xF80)
                for (index, byte) in input.bytes(upTo: 0xF80).enumerated() where offset + index < 0x1000 {
                    crb.write(UInt64(byte), at: UInt64(offset + index), width: 1)
                }
            case .locality:
                crb.write(input.flag() ? 1 : 2, at: 0x08, width: 4)
            case .start:
                let executed = tpm.executed.withLock { $0 }
                crb.write(1, at: 0x4C, width: 4)
                crb.drain()
                guard tpm.executed.withLock({ $0 }) > executed else { break }
                let header = (2..<6).reduce(UInt64(0)) { $0 << 8 | crb.read(at: 0x80 + UInt64($1), width: 1) }
                if header > 0xF80 { fatalError("tpm-crb: a response whose header claims more than the buffer") }
            case .cancel:
                crb.write(input.flag() ? 1 : 0, at: 0x48, width: 4)
            case .reset:
                crb.reset()
            case .answer:
                let length = input.flag() ? nil : 10 + input.choice(4991)
                tpm.answer.withLock { $0 = length }
            case .roundTrip:
                let restored = TPMCommandResponseBuffer(tpm: tpm)
                do {
                    try restored.restore(crb.capture())
                } catch {
                    fatalError("tpm-crb: a state that does not restore: \(error)")
                }
                if page(of: restored) != page(of: crb) { fatalError("tpm-crb: a restored CRB that reads otherwise") }
                crb = restored
            }
            crb.drain()
            if crb.read(at: 0x4C, width: 4) & 1 != 0 { fatalError("tpm-crb: Start reads 1 with no command running") }
            if (try? crb.capture()) == nil { fatalError("tpm-crb: no capture between commands") }
        }
    }

    private static func page(of crb: TPMCommandResponseBuffer) -> [UInt64] {
        stride(from: 0, to: 0x1000, by: 8).map { crb.read(at: UInt64($0), width: 8) }
    }

    // MARK: - Seeds, as TPMCommandResponseBufferTests drive the CRB

    struct Program {
        var program = FuzzProgram()

        mutating func operation(_ operation: Operation) {
            program.choice(operation.rawValue, of: Operation.allCases.count)
        }

        mutating func read(_ offset: Int, width: Int) {
            operation(.read)
            program.integer(UInt16(offset))
            program.choice(PlatformDeviceFuzz.widths.firstIndex(of: width) ?? 0, of: PlatformDeviceFuzz.widths.count)
        }

        mutating func write(_ value: UInt64, at offset: Int, width: Int = 4) {
            operation(.write)
            program.integer(value)
            program.integer(UInt16(offset))
            program.choice(PlatformDeviceFuzz.widths.firstIndex(of: width) ?? 0, of: PlatformDeviceFuzz.widths.count)
        }

        mutating func buffer(_ bytes: [UInt8], at offset: Int = 0) {
            operation(.buffer)
            program.integer(UInt16(offset))
            program.bytes(bytes)
        }

        mutating func locality(_ requested: Bool) {
            operation(.locality)
            program.flag(requested)
        }

        mutating func cancel(_ value: Bool) {
            operation(.cancel)
            program.flag(value)
        }

        mutating func answer(_ length: Int?) {
            operation(.answer)
            program.flag(length == nil)
            if let length { program.choice(length - 10, of: 4991) }
        }

        // Linux's crb_send: Cancel cleared, the command 8 bytes at a time and then by bytes, Start.
        mutating func sendAsLinux(_ command: [UInt8]) {
            locality(true)
            write(1, at: 0x40)
            cancel(false)
            var offset = 0
            while offset + 8 <= command.count {
                let value = command[offset..<offset + 8].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                write(value, at: 0x80 + offset, width: 8)
                offset += 8
            }
            for (index, byte) in command[offset...].enumerated() {
                write(UInt64(byte), at: 0x80 + offset + index, width: 1)
            }
            operation(.start)
        }
    }

    static var seeds: [FuzzSeed] {
        var linux = Program()
        linux.sendAsLinux(startup)
        linux.read(0x80, width: 8)
        linux.read(0x88, width: 4)
        linux.write(2, at: 0x40)
        linux.locality(false)
        linux.operation(.roundTrip)

        var edk2 = Program()
        edk2.locality(true)
        edk2.read(0x0C, width: 4)
        edk2.read(0x44, width: 4)
        edk2.write(1, at: 0x40)
        edk2.buffer(startup)
        edk2.write(0, at: 0x60)
        edk2.write(0x0C00_0080, at: 0x5C)
        edk2.write(0xF80, at: 0x58)
        edk2.write(0x0C00_0080, at: 0x68, width: 8)
        edk2.write(0xF80, at: 0x64)
        edk2.operation(.start)
        for offset in 0..<12 {
            edk2.read(0x80 + offset, width: 1)
        }
        edk2.write(2, at: 0x40)

        var oversizedHeader = Program()
        oversizedHeader.locality(true)
        oversizedHeader.buffer([0x80, 0x01, 0xFF, 0xFF, 0xFF, 0xFF, 0, 0, 0x01, 0x44])
        oversizedHeader.operation(.start)
        oversizedHeader.operation(.roundTrip)

        var oversizedResponse = Program()
        oversizedResponse.answer(5000)
        oversizedResponse.sendAsLinux(startup)
        oversizedResponse.read(0x80, width: 8)
        oversizedResponse.answer(0xF80)
        oversizedResponse.sendAsLinux(startup)
        oversizedResponse.operation(.roundTrip)

        var cancel = Program()
        cancel.sendAsLinux(startup)
        cancel.cancel(true)
        cancel.operation(.roundTrip)
        cancel.cancel(false)
        cancel.operation(.reset)
        cancel.operation(.start)
        cancel.locality(true)
        cancel.write(1 << 32, at: 0x48, width: 8)

        return [
            FuzzSeed("linux", linux.program.bytes), FuzzSeed("edk2", edk2.program.bytes),
            FuzzSeed("oversized-header", oversizedHeader.program.bytes),
            FuzzSeed("oversized-response", oversizedResponse.program.bytes), FuzzSeed("cancel", cancel.program.bytes),
        ]
    }

    // MARK: - tpm-fifo

    enum FIFOOperation: Int, CaseIterable {
        case read, write, command, status, access, answer, drain, reset, restore
    }

    static let fifoRegisters: [UInt64] = [
        0x00, 0x08, 0x0C, 0x10, 0x14, 0x18, 0x19, 0x1A, 0x1B, 0x24, 0x30, 0x80, 0xF00,
    ]
    static let answers = [0, 1, 6, 10, 64, 4096]

    static let fifo = FuzzTarget(
        name: "tpm-fifo", maximumSize: 8192,
        words: [0x18, 0x24, 0x80, 0x1000, 0x4000, 0x4FFF, 1 << 5, 1 << 6, 1 << 24, 4096],
        tokens: [startup], seeds: fifoSeeds
    ) { bytes in
        var input = FuzzInput(bytes)
        let tpm = StandIn()
        var interface = TPMInterface(tpm: tpm)
        defer { interface.drain() }
        while !input.isExhausted {
            switch FIFOOperation.allCases[input.choice(FIFOOperation.allCases.count)] {
            case .read:
                _ = interface.read(at: fifoOffset(&input), width: PlatformDeviceFuzz.width(&input))
            case .write:
                interface.write(
                    input.integer(UInt64.self), at: fifoOffset(&input), width: PlatformDeviceFuzz.width(&input))
            case .command:
                let locality = UInt64(input.choice(5)) << 12
                let wide = input.flag()
                let command = input.bytes(upTo: 4200)
                var start = 0
                // XDATA takes 8 bytes at a time, then what is left as 4, 2 and 1; the FIFO a byte at a time.
                while start < command.count {
                    let width = wide ? [8, 4, 2, 1].first { $0 <= command.count - start } ?? 1 : 1
                    let value = command[start..<start + width].reversed().reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
                    interface.write(value, at: locality | (wide ? 0x80 : 0x24), width: width)
                    start += width
                }
            case .status:
                let locality = UInt64(input.choice(5)) << 12
                let bits: [UInt64] = [1 << 6, 1 << 5, 1 << 1, 1 << 24]
                interface.write(bits[input.choice(bits.count)], at: locality | 0x18, width: 4)
            case .access:
                let locality = UInt64(input.choice(5)) << 12
                let bits: [UInt64] = [1 << 1, 1 << 5, 1 << 3, 1 << 4]
                interface.write(bits[input.choice(bits.count)], at: locality, width: 1)
            case .answer:
                let length =
                    input.flag() ? answers[input.choice(answers.count)] : Int(input.integer(UInt16.self)) % 4097
                let echoes = input.flag()
                tpm.answer.withLock { $0 = echoes ? nil : length }
            case .drain:
                interface.drain()
            case .reset:
                interface.reset()
            case .restore:
                interface.drain()
                let restored = TPMInterface(tpm: tpm)
                do {
                    try restored.restore(try interface.capture())
                } catch {
                    fatalError("tpm-fifo: a state the interface saved between commands did not restore: \(error)")
                }
                interface = restored
            }
        }
    }

    // A locality and a register of it, or any offset of the five.
    static func fifoOffset(_ input: inout FuzzInput) -> UInt64 {
        let locality = UInt64(input.choice(5)) << 12
        guard input.flag() else { return UInt64(input.integer(UInt16.self)) % MemoryMap.tpmSize }
        return locality | fifoRegisters[input.choice(fifoRegisters.count)] + UInt64(input.byte() % 4)
    }

    struct FIFOProgram {
        var program = FuzzProgram()

        mutating func operation(_ operation: FIFOOperation) {
            program.choice(operation.rawValue, of: FIFOOperation.allCases.count)
        }

        mutating func access(_ locality: Int, _ bit: Int) {
            operation(.access)
            program.choice(locality, of: 5)
            program.choice(bit, of: 4)
        }

        mutating func status(_ locality: Int, _ bit: Int) {
            operation(.status)
            program.choice(locality, of: 5)
            program.choice(bit, of: 4)
        }

        mutating func command(_ locality: Int, _ bytes: [UInt8], wide: Bool = false) {
            operation(.command)
            program.choice(locality, of: 5)
            program.flag(wide)
            program.bytes(bytes)
        }

        // `register` is one of fifoRegisters.
        mutating func read(_ locality: Int, _ register: UInt64, width: Int = 4) {
            operation(.read)
            program.choice(locality, of: 5)
            program.flag(true)
            program.choice(fifoRegisters.firstIndex(of: register) ?? 0, of: fifoRegisters.count)
            program.byte(0)
            program.choice(PlatformDeviceFuzz.widths.firstIndex(of: width) ?? 2, of: PlatformDeviceFuzz.widths.count)
        }
    }

    static var fifoSeeds: [FuzzSeed] {
        // EDK2's Tpm2DeviceLibDTpm in locality 0: request use, ready, the command a byte at a time, go, the response.
        var firmware = FIFOProgram()
        firmware.access(0, 0)
        firmware.status(0, 0)
        firmware.read(0, 0x18)
        firmware.command(0, startup)
        firmware.read(0, 0x18)
        firmware.status(0, 1)
        firmware.operation(.drain)
        firmware.read(0, 0x18)
        for _ in 0..<10 { firmware.read(0, 0x24, width: 1) }
        firmware.status(0, 2)
        firmware.read(0, 0x24, width: 4)
        firmware.status(0, 0)
        firmware.operation(.restore)

        // A driver of PTP's FIFO in locality 3 that seizes from locality 0 during a long answer, 8 bytes at a time
        // through TPM_XDATA_FIFO, then a reset.
        var seize = FIFOProgram()
        seize.operation(.answer)
        seize.program.flag(true)
        seize.program.choice(5, of: answers.count)
        seize.program.flag(false)
        seize.access(0, 0)
        seize.status(0, 0)
        seize.command(0, startup, wide: true)
        seize.status(0, 1)
        seize.access(3, 2)
        seize.read(3, 0x00, width: 1)
        seize.status(3, 0)
        seize.command(3, startup, wide: true)
        seize.status(3, 1)
        seize.operation(.drain)
        seize.read(3, 0x80, width: 8)
        seize.status(3, 3)
        seize.access(0, 3)
        seize.operation(.restore)
        seize.operation(.reset)

        return [FuzzSeed("firmware", firmware.program.bytes), FuzzSeed("seize", seize.program.bytes)]
    }
}
