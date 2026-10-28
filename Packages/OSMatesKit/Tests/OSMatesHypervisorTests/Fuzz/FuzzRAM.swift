import Darwin
import Foundation
import OSMatesTesting

@testable import OSMatesHypervisor

// One input's guest RAM: host memory of its exact size, so that AddressSanitizer's redzone starts right past its end.
final class FuzzRAM {
    static let base: UInt64 = 0x4000_0000
    let memory: GuestMemory

    init(size: Int) {
        guard let pointer = calloc(size, 1) else { fatalError("no memory for \(size) bytes of guest RAM") }
        memory = GuestMemory(base: Self.base, size: UInt64(size), pointer: pointer)
    }

    deinit {
        free(memory.pointer)
    }

    var size: Int { Int(memory.size) }

    // RAM's first and last bytes, the first past it, and addresses whose sums wrap past 2^64.
    static func words(size: Int) -> [UInt64] {
        let end = base + UInt64(size)
        return [base, end - 16, end - 1, end, 0xFFFF_FFFF_FFFF_FFF0, 0xFFFF_FFFF_FFFF_FFC0, 0xFFFF_FFFF_FFFF_FC00]
    }

    // An address the guest picks: anywhere in RAM, a 16-byte aligned one in RAM, one of the words, or any.
    func address(_ input: inout FuzzInput) -> UInt64 {
        let words = Self.words(size: size)
        switch input.choice(4) {
        case 0: return Self.base + UInt64(input.integer(UInt32.self)) % memory.size
        case 1: return Self.base + (UInt64(input.integer(UInt16.self)) << 4) % memory.size
        case 2: return words[input.choice(words.count)]
        default: return input.integer(UInt64.self)
        }
    }

    // The guest's own writes: up to 64 bytes anywhere in RAM.
    func poke(_ input: inout FuzzInput) {
        let offset = Int(input.integer(UInt32.self)) % size
        let bytes = input.bytes(upTo: min(64, size - offset))
        memory.write(Data(bytes), at: Self.base + UInt64(offset))
    }
}

extension FuzzProgram {
    // The encoding FuzzRAM.address reads back, for an address in RAM.
    mutating func address(_ address: UInt64) {
        choice(0, of: 4)
        integer(UInt32(address - FuzzRAM.base))
    }

    mutating func poke(_ offset: UInt64, _ bytes: [UInt8]) {
        integer(UInt32(offset))
        self.bytes(bytes)
    }
}
