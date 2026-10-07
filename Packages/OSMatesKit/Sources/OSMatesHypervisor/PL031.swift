import Foundation
import Synchronization

// The ARM PL031 real-time clock (ARM DDI 0224): seconds since 1970, which the guest can set.
final class PL031: MMIODevice {
    let base: UInt64
    let size = MemoryMap.deviceSize
    // What the guest set the clock to, relative to the host's.
    private let offset = Mutex<Int64>(0)

    init(base: UInt64) {
        self.base = base
    }

    func read(at register: UInt64, width: Int) -> UInt64 {
        if let identification = PrimeCell.identification(at: register, peripheral: [0x31, 0x10, 0x04, 0x00]) {
            return identification
        }
        switch register {
        case 0x000: return UInt64(Int64(Date.now.timeIntervalSince1970) + offset.withLock { $0 })
        case 0x00C: return 1  // started
        default: return 0
        }
    }

    func write(_ value: UInt64, at register: UInt64, width: Int) {
        // The load register sets the time.
        if register == 0x008 {
            offset.withLock { $0 = Int64(value) - Int64(Date.now.timeIntervalSince1970) }
        }
    }
}
