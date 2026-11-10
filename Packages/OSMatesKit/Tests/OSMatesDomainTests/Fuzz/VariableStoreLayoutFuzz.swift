import Foundation
import OSMatesTesting

@testable import OSMatesDomain

// A Windows machine's nvram.bin, which the guest's firmware writes, read by its headers before a firmware update: the
// layout never names a store, block map or working block outside what it read (ADR-0103, ADR-0172).
enum VariableStoreLayoutFuzz {
    static let target = FuzzTarget(
        name: "variable-store-layout", maximumSize: 0x2000 + 64,
        words: [0, 1, 2, 72, 0x1000, 0x2000, 0xFE0, 0x3FFB8, 0x40000, UInt64(UInt32.max)],
        tokens: ["_FVH"].map { Array($0.utf8) },
        seeds: seeds
    ) { bytes in
        let head = Data(bytes)
        guard let layout = try? FirmwareVariableStore.layout(of: head, fileSize: UInt64(bytes.count)) else { return }
        guard layout.headerLength >= 64, layout.blocks.count <= 64,
            layout.storeOffset + layout.storeSize <= bytes.count
        else { fatalError("variable-store-layout: a store outside the file") }
        if let block = layout.workingBlock, block.offset + 32 > bytes.count {
            fatalError("variable-store-layout: a working block outside what was read")
        }
        _ = layout.difference(from: FirmwareVariableStoreTests.layout)
    }

    static var seeds: [FuzzSeed] {
        [
            FuzzSeed("blank", [UInt8](FirmwareVariableStoreTests.blank())),
            FuzzSeed("working-block", [UInt8](FirmwareVariableStoreTests.withWorkingBlock())),
        ]
    }
}
