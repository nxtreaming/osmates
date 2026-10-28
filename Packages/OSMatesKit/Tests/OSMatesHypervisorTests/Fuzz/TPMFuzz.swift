import Foundation
import OSMatesTesting
import Synchronization

@testable import OSMatesHypervisor

// Each operation waits for the command it started, so an input runs the same each time.
enum TPMFuzz {
    enum Operation: Int, CaseIterable {
        case read, write, buffer, locality, start, cancel, reset, answer, roundTrip
    }

    static let widths = [1, 2, 4, 8]
    // TPM2_Startup(TPM_SU_CLEAR).
    static let startup: [UInt8] = [0x80, 0x01, 0, 0, 0, 12, 0, 0, 0x01, 0x44, 0, 0]

    // Its responses' headers give their size, as libtpms' do.
    final class StandIn: TrustedPlatformModule {
        let bufferSize = 4096
        // The length of a fixed answer, or nil to echo.
        let answer = Mutex<Int?>(nil)
        let executed = Mutex(0)

        func execute(_ command: Data, locality: UInt8) -> Data {
            executed.withLock { $0 += 1 }
            var response = answer.withLock { $0 }.map { Data(repeating: 0xA5, count: $0) } ?? command
            withUnsafeBytes(of: UInt32(response.count).bigEndian) { response.replaceSubrange(2..<6, with: $0) }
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
                _ = crb.read(at: offset, width: widths[input.choice(widths.count)])
            case .write:
                let value = input.integer(UInt64.self)
                let offset = UInt64(input.integer(UInt16.self) % 0x1000)
                crb.write(value, at: offset, width: widths[input.choice(widths.count)])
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
            program.choice(widths.firstIndex(of: width) ?? 0, of: widths.count)
        }

        mutating func write(_ value: UInt64, at offset: Int, width: Int = 4) {
            operation(.write)
            program.integer(value)
            program.integer(UInt16(offset))
            program.choice(widths.firstIndex(of: width) ?? 0, of: widths.count)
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
}
