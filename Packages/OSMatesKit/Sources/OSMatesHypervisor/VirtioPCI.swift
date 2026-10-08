import Foundation

// A virtio device over PCI (VIRTIO 1.3, 4.1, whose section numbers these are), without the legacy interface. Its
// structures are in one 64-bit memory BAR, with the MSI-X table after them. A subclass handles its queues and its
// device-specific configuration with `lock` held.
class VirtioPCIFunction: PCIFunction, @unchecked Sendable {
    static let noVector: UInt16 = 0xFFFF
    static let version1: UInt64 = 1 << 32

    // Device status bits (2.1).
    static let acknowledge: UInt8 = 1
    static let driver: UInt8 = 2
    static let driverOK: UInt8 = 4
    static let featuresOK: UInt8 = 8
    static let needsReset: UInt8 = 64
    static let failed: UInt8 = 128

    private enum Region {
        static let common: UInt64 = 0x0000
        static let interruptStatus: UInt64 = 0x1000
        static let device: UInt64 = 0x2000
        static let notify: UInt64 = 0x3000
        static let size: UInt64 = 0x1000
        static let table: UInt64 = 0x4000
        static let pending: UInt64 = 0x5000
    }
    private static let notifyMultiplier: UInt32 = 4

    let memory: GuestMemory
    let deviceLock = NSLock()
    private let offeredFeatures: UInt64
    private var deviceFeatureSelect: UInt32 = 0
    private var driverFeatureSelect: UInt32 = 0
    private(set) var negotiatedFeatures: UInt64 = 0
    private var status: UInt8 = 0
    private var configurationVector = VirtioPCIFunction.noVector
    private var configurationGeneration: UInt8 = 0
    private var queueSelect: UInt16 = 0
    var queues: [Virtqueue]
    private var interruptStatus: UInt8 = 0
    // The BAR access the VIRTIO_PCI_CAP_PCI_CFG capability describes.
    private var access: (bar: UInt8, offset: UInt32, length: UInt32) = (0, 0, 0)

    // `deviceType` is the Virtio Device ID (5); `features` are the device's own, below bit 24.
    init(
        memory: GuestMemory, deviceType: UInt16, classCode: UInt32, features: UInt64, queueCount: Int,
        interruptLine: @escaping @Sendable (Bool) -> Void, sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        self.memory = memory
        offeredFeatures = features | Self.version1
        queues = [Virtqueue](repeating: Virtqueue(), count: queueCount)
        func capability(_ type: UInt8, offset: UInt64, length: UInt64, extra: [UInt8] = []) -> [UInt8] {
            [0x09, 0, UInt8(16 + extra.count), type, 0, 0, 0, 0] + AML.bytes(UInt32(offset))
                + AML.bytes(UInt32(length)) + extra
        }
        let capabilities = [
            capability(1, offset: Region.common, length: 0x40),
            capability(
                2, offset: Region.notify, length: UInt64(queueCount) * UInt64(Self.notifyMultiplier),
                extra: AML.bytes(Self.notifyMultiplier)),
            capability(3, offset: Region.interruptStatus, length: 1),
            capability(4, offset: Region.device, length: Region.size),
            capability(5, offset: 0, length: 0, extra: [0, 0, 0, 0]),
        ]
        // Non-transitional: a device ID of 0x1040 plus the type, revision 1, and a subsystem ID of 0x40 or more.
        let vectors = queueCount + 1
        super.init(
            vendor: 0x1AF4, device: 0x1040 + deviceType, classCode: classCode, revision: 1,
            subsystem: (0x1AF4, 0x1100), bars: [0: BAR(size: 0x8000, is64Bit: true)],
            messageTable: MessageTable(bar: 0, table: Region.table, pending: Region.pending, vectors: vectors),
            capabilities: capabilities, interruptLine: interruptLine, sendMessage: sendMessage)
    }

    // MARK: - Subclass hooks

    // The device-specific configuration, read and written with `deviceLock` held.
    func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 { 0 }
    func writeDeviceSpecific(_ value: UInt64, at offset: UInt64, width: Int) {}
    // The driver made buffers available on the queue, with `deviceLock` held.
    func process(queue index: Int) {}
    // The device starts over, with `deviceLock` held.
    func resetDeviceSpecific() {}

    // Returns a chain to the driver and interrupts it unless it asked not to be (4.1.5.3), with `deviceLock` held.
    func complete(_ chain: Virtqueue.Chain, written: Int, on index: Int) {
        guard queues[index].putUsed(chain, written: written, in: memory) else { return }
        notify(vector: queues[index].vector, status: 1)
    }

    private func notify(vector: UInt16, status bit: UInt8) {
        if vector != Self.noVector, signal(vector: Int(vector)) { return }
        // With MSI-X off, the ISR status and INTx (4.1.4.5).
        if !messagesAreEnabled {
            interruptStatus |= bit
            raiseInterrupt(true)
        }
    }

    private var messagesAreEnabled: Bool {
        lock.withLock { messageSignaledInterruptsEnabled }
    }

    // MARK: - Reset

    override func resetDevice() {
        deviceLock.withLock { resetTransport() }
    }

    private func resetTransport() {
        deviceFeatureSelect = 0
        driverFeatureSelect = 0
        negotiatedFeatures = 0
        status = 0
        configurationVector = Self.noVector
        queueSelect = 0
        queues = [Virtqueue](repeating: Virtqueue(), count: queues.count)
        interruptStatus = 0
        raiseInterrupt(false)
        resetDeviceSpecific()
    }

    // MARK: - BAR

    override func readBAR(_ index: Int, at offset: UInt64, width: Int) -> UInt64 {
        if let value = readMessageTable(index, at: offset, width: width) { return value }
        guard index == 0 else { return 0 }
        return deviceLock.withLock {
            switch offset {
            case Region.common..<Region.common + 0x40:
                return readCommon(at: offset - Region.common, width: width)
            case Region.interruptStatus:
                // Reading the ISR status clears it and deasserts INTx (4.1.4.5).
                let value = interruptStatus
                interruptStatus = 0
                raiseInterrupt(false)
                return UInt64(value)
            case Region.device..<Region.device + Region.size:
                return readDeviceSpecific(at: offset - Region.device, width: width)
            default:
                return 0
            }
        }
    }

    override func writeBAR(_ index: Int, _ value: UInt64, at offset: UInt64, width: Int) {
        if writeMessageTable(index, value, at: offset, width: width) { return }
        guard index == 0 else { return }
        deviceLock.withLock {
            switch offset {
            case Region.common..<Region.common + 0x40:
                writeCommon(value, at: offset - Region.common, width: width)
            case Region.device..<Region.device + Region.size:
                writeDeviceSpecific(value, at: offset - Region.device, width: width)
            case Region.notify..<Region.notify + Region.size:
                // The queue's index, at its notification address (4.1.5.2).
                let queue = Int((offset - Region.notify) / UInt64(Self.notifyMultiplier))
                guard status & Self.driverOK != 0, queues.indices.contains(queue), queues[queue].enabled else {
                    return
                }
                process(queue: queue)
            default:
                break
            }
        }
    }

    // MARK: - Common configuration (4.1.4.3)

    private func readCommon(at offset: UInt64, width: Int) -> UInt64 {
        // 64-bit fields are read as two 32-bit halves, and 8-byte reads as both.
        if width == 8 {
            return readCommon(at: offset, width: 4) | readCommon(at: offset + 4, width: 4) << 32
        }
        let selected = queues.indices.contains(Int(queueSelect)) ? Int(queueSelect) : nil
        let queue = selected.map { queues[$0] }
        let value: UInt64
        switch offset {
        case 0x00: value = UInt64(deviceFeatureSelect)
        case 0x04:
            value = deviceFeatureSelect < 2 ? offeredFeatures >> (32 * UInt64(deviceFeatureSelect)) & 0xFFFF_FFFF : 0
        case 0x08: value = UInt64(driverFeatureSelect)
        case 0x0C:
            value = driverFeatureSelect < 2 ? negotiatedFeatures >> (32 * UInt64(driverFeatureSelect)) & 0xFFFF_FFFF : 0
        case 0x10: value = UInt64(configurationVector)
        case 0x12: value = UInt64(queues.count)
        case 0x14: value = UInt64(status)
        case 0x15: value = UInt64(configurationGeneration)
        case 0x16: value = UInt64(queueSelect)
        case 0x18: value = UInt64(queue?.size ?? 0)
        case 0x1A: value = UInt64(queue?.vector ?? Self.noVector)
        case 0x1C: value = queue?.enabled == true ? 1 : 0
        case 0x1E: value = UInt64(selected ?? 0)
        case 0x20, 0x24: value = (queue?.descriptors ?? 0) >> (offset == 0x24 ? 32 : 0) & 0xFFFF_FFFF
        case 0x28, 0x2C: value = (queue?.driverArea ?? 0) >> (offset == 0x2C ? 32 : 0) & 0xFFFF_FFFF
        case 0x30, 0x34: value = (queue?.deviceArea ?? 0) >> (offset == 0x34 ? 32 : 0) & 0xFFFF_FFFF
        case 0x38: value = UInt64(selected ?? 0)
        default: value = 0
        }
        return width == 1 ? value & 0xFF : width == 2 ? value & 0xFFFF : value
    }

    private func writeCommon(_ value: UInt64, at offset: UInt64, width: Int) {
        if width == 8 {
            writeCommon(value & 0xFFFF_FFFF, at: offset, width: 4)
            writeCommon(value >> 32, at: offset + 4, width: 4)
            return
        }
        let selected = queues.indices.contains(Int(queueSelect)) ? Int(queueSelect) : nil
        func setHalf(_ field: inout UInt64, high: Bool) {
            field = high ? field & 0xFFFF_FFFF | value << 32 : field & ~0xFFFF_FFFF | value & 0xFFFF_FFFF
        }
        switch offset {
        case 0x00: deviceFeatureSelect = UInt32(truncatingIfNeeded: value)
        case 0x08: driverFeatureSelect = UInt32(truncatingIfNeeded: value)
        case 0x0C where driverFeatureSelect < 2 && status & Self.featuresOK == 0:
            let shift = 32 * UInt64(driverFeatureSelect)
            negotiatedFeatures = negotiatedFeatures & ~(0xFFFF_FFFF << shift) | (value & 0xFFFF_FFFF) << shift
        case 0x10: configurationVector = mapped(UInt16(truncatingIfNeeded: value))
        case 0x14: writeStatus(UInt8(truncatingIfNeeded: value))
        case 0x16: queueSelect = UInt16(truncatingIfNeeded: value)
        case 0x18 where selected != nil:
            // A power of 2, no larger than the device's (4.1.4.3.2).
            let size = UInt16(truncatingIfNeeded: value)
            if size > 0, size <= Virtqueue.maximumSize, size & (size - 1) == 0, let selected {
                queues[selected].size = size
            }
        case 0x1A: if let selected { queues[selected].vector = mapped(UInt16(truncatingIfNeeded: value)) }
        case 0x1C: if let selected, value & 1 != 0 { queues[selected].enabled = true }
        case 0x20, 0x24: if let selected { setHalf(&queues[selected].descriptors, high: offset == 0x24) }
        case 0x28, 0x2C: if let selected { setHalf(&queues[selected].driverArea, high: offset == 0x2C) }
        case 0x30, 0x34: if let selected { setHalf(&queues[selected].deviceArea, high: offset == 0x34) }
        default: break
        }
    }

    // A vector outside the table maps to nothing, which the driver reads back (4.1.5.1.2).
    private func mapped(_ vector: UInt16) -> UInt16 {
        vector < queues.count + 1 ? vector : Self.noVector
    }

    // Writing 0 resets the device; FEATURES_OK stays clear for features the device did not offer (3.1.1).
    private func writeStatus(_ value: UInt8) {
        guard value != 0 else {
            resetTransport()
            return
        }
        var next = value
        if next & Self.featuresOK != 0, status & Self.featuresOK == 0 {
            let acceptable = negotiatedFeatures & ~offeredFeatures == 0 && negotiatedFeatures & Self.version1 != 0
            if !acceptable { next &= ~Self.featuresOK }
        }
        status = next
    }

    // MARK: - VIRTIO_PCI_CAP_PCI_CFG (4.1.4.9)

    private var accessWindow: Range<Int> {
        let start = capabilityOffsets.last ?? 0
        return start + 4..<start + 20
    }

    override func readDeviceConfiguration(at offset: Int, width: Int) -> UInt64? {
        let window = accessWindow
        guard window.contains(offset) else { return nil }
        let (bar, start, length) = deviceLock.withLock { (access.bar, access.offset, access.length) }
        let field = offset - window.lowerBound
        if field >= 12 {
            guard [1, 2, 4].contains(length), bar == 0 else { return 0 }
            let value = readBAR(0, at: UInt64(start), width: Int(length))
            return value >> (8 * UInt64(field - 12))
        }
        var bytes = [UInt8](repeating: 0, count: 12)
        bytes[0] = bar
        bytes.replaceSubrange(4..<8, with: AML.bytes(start))
        bytes.replaceSubrange(8..<12, with: AML.bytes(length))
        return (0..<width).reduce(0) { result, index in
            field + index < 12 ? result | UInt64(bytes[field + index]) << (8 * UInt64(index)) : result
        }
    }

    override func writeDeviceConfiguration(_ value: UInt64, at offset: Int, width: Int) -> Bool {
        let window = accessWindow
        guard window.contains(offset) else { return false }
        let field = offset - window.lowerBound
        if field >= 12 {
            let (bar, start, length) = deviceLock.withLock { (access.bar, access.offset, access.length) }
            if [1, 2, 4].contains(length), bar == 0 {
                writeBAR(0, value, at: UInt64(start), width: Int(length))
            }
            return true
        }
        deviceLock.withLock {
            for index in 0..<width where field + index < 12 {
                let byte = UInt8(truncatingIfNeeded: value >> (8 * UInt64(index)))
                switch field + index {
                case 0: access.bar = byte
                case 4..<8:
                    let shift = UInt32(8 * (field + index - 4))
                    access.offset = access.offset & ~(0xFF << shift) | UInt32(byte) << shift
                case 8..<12:
                    let shift = UInt32(8 * (field + index - 8))
                    access.length = access.length & ~(0xFF << shift) | UInt32(byte) << shift
                default: break
                }
            }
        }
        return true
    }

    // The device cannot go on until the driver resets it (2.1.2), with `deviceLock` held.
    func needsReset() {
        status |= Self.needsReset
        announceConfigurationChange()
    }

    // The device-specific configuration changed: a new generation, and an interrupt (4.1.5.4).
    func announceConfigurationChange() {
        configurationGeneration &+= 1
        guard status & Self.driverOK != 0 else { return }
        notify(vector: configurationVector, status: 2)
    }
}
