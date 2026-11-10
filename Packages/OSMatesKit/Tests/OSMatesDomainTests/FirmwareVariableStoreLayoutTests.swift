import Foundation
import Testing

@testable import OSMatesDomain

// A store's layout comes from its headers alone, so a store Windows wrote, or one with a damaged variable, still gives
// it; another block map, store size or write queue is another layout (ADR-0172).
extension FirmwareVariableStoreTests {
    static let workingBlockSignature = UUID(uuidString: "9E58292B-7C68-497D-A0CE-6500FD9F1B95")!

    // The blank volume with EDK2's fault-tolerant working block header in its second block.
    static func withWorkingBlock(queue: UInt64 = 0xFE0) -> Data {
        var volume = blank()
        var header = workingBlockSignature.efi
        header.append(little: UInt32(0))
        header.append(contentsOf: [0xFE, 0xFF, 0xFF, 0xFF])
        header.append(little: queue)
        volume.replaceSubrange(0x1000..<0x1000 + header.count, with: header)
        return volume
    }

    static let layout = FirmwareVariableStore.Layout(
        fileSize: 0x2000, volumeLength: 0x2000, headerLength: 72, blocks: [.init(count: 2, length: 0x1000)],
        storeOffset: 72, storeSize: 0x1000 - 72, workingBlock: .init(offset: 0x1000, writeQueueSize: 0xFE0))

    @Test func readsTheLayoutFromHeadersOnly() throws {
        #expect(try FirmwareVariableStore.layout(of: Self.withWorkingBlock(), fileSize: 0x2000) == Self.layout)
        #expect(Self.layout.difference(from: Self.layout) == nil)

        // A variable whose name runs past the store: the store does not read, its layout does.
        var damaged = Self.withWorkingBlock()
        damaged.replaceSubrange(Self.storeStart..<Self.storeStart + 3, with: [0xAA, 0x55, 0x3F])
        damaged.replaceSubrange(Self.storeStart + 36..<Self.storeStart + 40, with: [0, 0, 0x10, 0])
        #expect(throws: FirmwareVariableStoreError.self) { try FirmwareVariableStore(image: damaged) }
        #expect(try FirmwareVariableStore.layout(of: damaged, fileSize: 0x2000) == Self.layout)

        #expect(try FirmwareVariableStore.layout(of: Self.blank(), fileSize: 0x2000).workingBlock == nil)
    }

    @Test func tellsLayoutsApartAndSaysHow() throws {
        let queue = try FirmwareVariableStore.layout(of: Self.withWorkingBlock(queue: 0x7E0), fileSize: 0x2000)
        #expect(queue != Self.layout)
        #expect(queue.difference(from: Self.layout)?.contains("fault-tolerant write area") == true)

        let bigger = try FirmwareVariableStore.layout(of: Self.withWorkingBlock(), fileSize: 0x4000)
        #expect(bigger.difference(from: Self.layout) == "its file is 16384 bytes, not 8192")

        var blocks = Self.withWorkingBlock()
        blocks.replaceSubrange(56..<60, with: [3, 0, 0, 0])
        let more = try FirmwareVariableStore.layout(of: blocks, fileSize: 0x2000)
        #expect(more.difference(from: Self.layout) == "its blocks are 3 of 4096 bytes, not 2 of 4096 bytes")

        var store = Self.withWorkingBlock()
        store.replaceSubrange(72 + 16..<72 + 20, with: [0xB8, 0x07, 0, 0])
        let smaller = try FirmwareVariableStore.layout(of: store, fileSize: 0x2000)
        #expect(smaller.difference(from: Self.layout) == "its variable store is 1976 bytes at 72, not 4024 at 72")
        #expect(smaller.workingBlock == nil, "no working block header right after a store that ends elsewhere")
    }

    @Test func refusesWhatIsNoVariableVolume() {
        #expect(throws: FirmwareVariableStoreError.notAVariableVolume) {
            try FirmwareVariableStore.layout(of: Data(count: 0x2000), fileSize: 0x2000)
        }
        #expect(throws: FirmwareVariableStoreError.notAVariableVolume) {
            try FirmwareVariableStore.layout(of: Self.blank().prefix(60), fileSize: 0x2000)
        }
        // A block map that never ends within the header.
        var endless = Self.blank()
        endless.replaceSubrange(64..<72, with: [1, 0, 0, 0, 0, 0x10, 0, 0])
        #expect(throws: FirmwareVariableStoreError.notAVariableVolume) {
            try FirmwareVariableStore.layout(of: endless, fileSize: 0x2000)
        }
        #expect(throws: FirmwareVariableStoreError.notAnAuthenticatedStore) {
            try FirmwareVariableStore.layout(of: Self.blank(), fileSize: 0x800)
        }
        var other = Self.blank()
        other.replaceSubrange(72..<88, with: Data(count: 16))
        #expect(throws: FirmwareVariableStoreError.notAnAuthenticatedStore) {
            try FirmwareVariableStore.layout(of: other, fileSize: 0x2000)
        }
    }
}
