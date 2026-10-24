import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// The VM Generation ID as the firmware's table loader and the guest find it (ADR-0064).
@Suite struct GenerationCounterTests {
    static let base: UInt64 = 0x4000_0000
    let memory: GuestMemory
    static let generation = MachineGeneration(
        value: UUID(uuidString: "00112233-4455-6677-8899-AABBCCDDEEFF") ?? UUID(), volume: "volume")

    init() {
        let pointer = UnsafeMutableRawPointer.allocate(byteCount: 1 << 20, alignment: 4096)
        pointer.initializeMemory(as: UInt8.self, repeating: 0, count: 1 << 20)
        memory = GuestMemory(base: Self.base, size: 1 << 20, pointer: pointer)
    }

    // The address WRITE_POINTER writes into etc/vmgenid_addr, little-endian.
    func guestWrites(_ address: UInt64, to counter: GenerationCounter) {
        let file = counter.files.first { $0.name == GenerationCounter.addressFile }
        file?.written?(Data(AML.bytes(address)))
    }

    func value(at address: UInt64) -> [UInt8] {
        Array(memory.read(address, count: 16) ?? Data())
    }

    // Microsoft's GUID order: the first three fields little-endian.
    static let bytes: [UInt8] = [
        0x33, 0x22, 0x11, 0x00, 0x55, 0x44, 0x77, 0x66, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF,
    ]

    @Test func writesTheValueWhenTheGuestWritesItsAddress() {
        let counter = GenerationCounter(memory: memory, generation: Self.generation)
        let address = Self.base + 0x8000 + UInt64(GenerationCounter.valueOffset)
        guestWrites(address, to: counter)
        #expect(value(at: address) == Self.bytes)
        #expect(counter.saved == GenerationCounter.SavedState(address: address, value: Self.generation.value))
    }

    @Test func ignoresAnAddressOutsideMemory() {
        let counter = GenerationCounter(memory: memory, generation: Self.generation)
        guestWrites(Self.base + (1 << 20) - 8, to: counter)
        #expect(counter.saved.address == nil)
    }

    // QemuFwCfgAcpi.c's UndoCmdWritePointer: a rollback revokes the address before the firmware frees the blob.
    @Test func forgetsARevokedAddress() throws {
        let counter = GenerationCounter(memory: memory, generation: .random(onVolume: nil))
        let address = Self.base + 0x9000
        guestWrites(address, to: counter)
        guestWrites(0, to: counter)
        #expect(counter.saved == GenerationCounter.SavedState(address: nil, value: nil))
        memory.write(Data(count: 16), at: address)
        let restored = GenerationCounter(memory: memory, generation: Self.generation)
        #expect(try !restored.restore(counter.saved))
        #expect(value(at: address) == [UInt8](repeating: 0, count: 16), "nothing written where the blob was")
    }

    // The firmware measures the blob into PCR 1, so it must not change with the generation.
    @Test func keepsTheBlobTheSameForEveryGeneration() {
        let blobs = [Self.generation, .random(onVolume: nil)].map { generation in
            GenerationCounter(memory: memory, generation: generation).files.first {
                $0.name == GenerationCounter.blobFile
            }?.data
        }
        #expect(blobs[0] == Data(count: 4096) && blobs[0] == blobs[1])
        let address = GenerationCounter(memory: memory, generation: Self.generation).files.first {
            $0.name == GenerationCounter.addressFile
        }
        #expect(address?.written != nil, "the guest writes the address")
        #expect(address?.data == Data(count: 8))
    }

    @Test func writesTheNewValueAtRestore() throws {
        let saved = GenerationCounter(memory: memory, generation: .random(onVolume: nil))
        let address = Self.base + 0x9000
        guestWrites(address, to: saved)
        let restored = GenerationCounter(memory: memory, generation: Self.generation)
        #expect(try restored.restore(saved.saved), "the guest is to be told")
        #expect(value(at: address) == Self.bytes)
    }

    @Test func raisesNoInterruptWhenUnchanged() throws {
        let saved = GenerationCounter(memory: memory, generation: Self.generation)
        let address = Self.base + 0x9000
        guestWrites(address, to: saved)
        memory.write(Data(count: 16), at: address)
        let restored = GenerationCounter(memory: memory, generation: Self.generation)
        #expect(try !restored.restore(saved.saved))
        #expect(value(at: address) == [UInt8](repeating: 0, count: 16), "the memory holds the guest's value already")
        #expect(throws: HypervisorError.self) {
            try restored.restore(GenerationCounter.SavedState(address: Self.base + (1 << 20), value: nil))
        }
    }

    @Test func forgetsTheAddressAtAReset() {
        let counter = GenerationCounter(memory: memory, generation: Self.generation)
        guestWrites(Self.base + 0x9000, to: counter)
        counter.reset()
        #expect(counter.saved == GenerationCounter.SavedState(address: nil, value: nil))
    }
}
