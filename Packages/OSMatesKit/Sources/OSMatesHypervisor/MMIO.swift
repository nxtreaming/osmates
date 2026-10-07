// A device the guest reaches through memory-mapped registers. Accesses come from any vCPU thread.
protocol MMIODevice: AnyObject, Sendable {
    var base: UInt64 { get }
    var size: UInt64 { get }
    func read(at offset: UInt64, width: Int) -> UInt64
    func write(_ value: UInt64, at offset: UInt64, width: Int)
}

// A device that starts over when the machine resets.
protocol Resettable: AnyObject {
    func reset()
}

struct MMIOBus: Sendable {
    let devices: [any MMIODevice]

    func device(at address: UInt64) -> (device: any MMIODevice, offset: UInt64)? {
        for device in devices where address >= device.base && address - device.base < device.size {
            return (device, address - device.base)
        }
        return nil
    }
}

// The identification registers ARM PrimeCell peripherals have at the end of their register block.
enum PrimeCell {
    static func identification(at offset: UInt64, peripheral: [UInt8]) -> UInt64? {
        let cell: [UInt8] = [0x0D, 0xF0, 0x05, 0xB1]
        return switch offset {
        case 0xFE0...0xFEC: UInt64(peripheral[Int(offset - 0xFE0) / 4])
        case 0xFF0...0xFFC: UInt64(cell[Int(offset - 0xFF0) / 4])
        default: nil
        }
    }
}
