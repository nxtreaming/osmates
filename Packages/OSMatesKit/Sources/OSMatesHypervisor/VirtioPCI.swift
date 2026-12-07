import Foundation

// A virtio device over PCI (VIRTIO 1.3, 4.1, whose section numbers these are), without the legacy interface. Its
// structures are in 32 KiB of one 64-bit memory BAR, with the MSI-X table after them: at the BAR's start, or at its end
// for a device whose driver takes the start for a framebuffer. A device may make the BAR larger, and give each of its
// shared memory regions a 64-bit prefetchable BAR of its own (VIRTIO 1.4, 4.1.4.7).
// A subclass handles its queues and its device-specific configuration with `deviceLock` held. Work it does
// off the vCPU threads writes guest memory only with `deviceLock` held, and through `unlessReset` when it read the
// queues before it took the lock, so that nothing reaches memory the driver took back with a reset. After `stop` it
// writes none.
class VirtioPCIFunction: PCIFunction, @unchecked Sendable {
    static let noVector: UInt16 = 0xFFFF
    // The transport's features (6): VIRTIO_F_INDIRECT_DESC, VIRTIO_F_EVENT_IDX and VIRTIO_F_VERSION_1.
    static let indirectDescriptors: UInt64 = 1 << 28
    static let eventIndex: UInt64 = 1 << 29
    static let version1: UInt64 = 1 << 32

    // Device status bits (2.1).
    static let driverOK: UInt8 = 4
    static let featuresOK: UInt8 = 8
    static let needsReset: UInt8 = 64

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
    private let queueSizes: [UInt16]
    // Where in BAR 0 the structures start; the driver finds them through the capabilities.
    let structuresOffset: UInt64
    var queues: [Virtqueue]
    // Work that began before the latest reset is void.
    private(set) var resets = 0
    private var isStopped = false
    private var interruptStatus: UInt8 = 0
    // The driver read the ISR status since the last reset: it takes INTx, where a firmware driver polls.
    private(set) var readsInterruptStatus = false
    // The BAR access the VIRTIO_PCI_CAP_PCI_CFG capability describes.
    private var access: (bar: UInt8, offset: UInt32, length: UInt32) = (0, 0, 0)
    // While the machine is saved, notifications wait, by vector and by ISR bit (ADR-0064).
    private(set) var isQuiesced = false
    private var deferred = Notifications()

    static let structuresSize: UInt64 = 0x8000
    static let sharedMemoryCapability: UInt8 = 8

    // A shared memory region (VIRTIO 1.4, 2.10): its ID and the BAR, after BAR 0's two registers, that it fills.
    struct SharedMemoryRegion: Equatable, Sendable {
        var id: UInt8
        var bar: Int
        // A power of 2.
        var size: UInt64
    }

    // `deviceType` is the Virtio Device ID (5); `features` are the device's own; `queueSizes` the largest size of
    // each queue; `barSize` a power of 2 of at least `structuresSize`, which holds the structures at
    // `structuresOffset`, a multiple of their size; `revision` 1 or more. A `powerManaged` function
    // has D3hot with No_Soft_Reset, so that Linux keeps the device as it is through suspend to idle (ADR-0178).
    init(
        memory: GuestMemory, deviceType: UInt16, classCode: UInt32, revision: UInt8 = 1, features: UInt64,
        queueSizes: [UInt16], barSize: UInt64 = structuresSize, structuresOffset: UInt64 = 0,
        sharedMemory: [SharedMemoryRegion] = [], powerManaged: Bool = false,
        interruptLine: @escaping @Sendable (Bool) -> Void,
        sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void
    ) {
        precondition(revision >= 1)
        precondition(
            structuresOffset % Self.structuresSize == 0
                && structuresOffset + Self.structuresSize <= max(barSize, Self.structuresSize))
        precondition(
            sharedMemory.allSatisfy { (2...4).contains($0.bar) && $0.bar % 2 == 0 && $0.size & ($0.size - 1) == 0 }
                && Set(sharedMemory.map(\.bar)).count == sharedMemory.count)
        self.memory = memory
        offeredFeatures = features | Self.indirectDescriptors | Self.eventIndex | Self.version1
        self.queueSizes = queueSizes
        self.structuresOffset = structuresOffset
        queues = queueSizes.map(Virtqueue.init(maximumSize:))
        let queueCount = queueSizes.count
        func capability(_ type: UInt8, offset: UInt64, length: UInt64, extra: [UInt8] = []) -> [UInt8] {
            [0x09, 0, UInt8(16 + extra.count), type, 0, 0, 0, 0] + AML.bytes(UInt32(structuresOffset + offset))
                + AML.bytes(UInt32(length)) + extra
        }
        // virtio_pci_cap64: the region's ID in `id`, and the offset's and length's upper halves after the cap.
        func region(_ shared: SharedMemoryRegion) -> [UInt8] {
            [0x09, 0, 24, Self.sharedMemoryCapability, UInt8(shared.bar), shared.id, 0, 0] + AML.bytes(UInt32(0))
                + AML.bytes(UInt32(truncatingIfNeeded: shared.size)) + AML.bytes(UInt32(0))
                + AML.bytes(UInt32(truncatingIfNeeded: shared.size >> 32))
        }
        // VIRTIO_PCI_CAP_PCI_CFG stays last, where its window is.
        let capabilities =
            [
                capability(1, offset: Region.common, length: 0x40),
                capability(
                    2, offset: Region.notify, length: UInt64(queueCount) * UInt64(Self.notifyMultiplier),
                    extra: AML.bytes(Self.notifyMultiplier)),
                capability(3, offset: Region.interruptStatus, length: 1),
                capability(4, offset: Region.device, length: Region.size),
            ].map { Capability($0) } + sharedMemory.map { Capability(region($0)) }
            + (powerManaged ? [Capability.powerManagementWithoutWake] : [])
            + [Capability([0x09, 0, 20, 5, 0, 0, 0, 0] + AML.bytes(UInt32(0)) + AML.bytes(UInt32(0)) + [0, 0, 0, 0])]
        var bars = [0: BAR(size: max(barSize, Self.structuresSize), is64Bit: true)]
        for shared in sharedMemory {
            bars[shared.bar] = BAR(size: shared.size, is64Bit: true, isPrefetchable: true)
        }
        // Non-transitional: a device ID of 0x1040 plus the type, revision 1 or more, and a subsystem ID of 0x40 or more.
        let vectors = queueCount + 1
        super.init(
            vendor: 0x1AF4, device: 0x1040 + deviceType, classCode: classCode, revision: revision,
            bars: bars,
            messageTable: MessageTable(
                bar: 0, table: structuresOffset + Region.table, pending: structuresOffset + Region.pending,
                vectors: vectors),
            capabilities: capabilities, interruptLine: interruptLine, sendMessage: sendMessage)
    }

    // MARK: - Subclass hooks

    // The device-specific configuration, read and written with `deviceLock` held.
    func readDeviceSpecific(at offset: UInt64, width: Int) -> UInt64 { 0 }
    // A little-endian read of a configuration's bytes, with zeros past their end.
    static func read(_ bytes: [UInt8], at offset: UInt64, width: Int) -> UInt64 {
        (0..<width).reduce(0) { value, index in
            let position = Int(offset) + index
            return position < bytes.count ? value | UInt64(bytes[position]) << (8 * UInt64(index)) : value
        }
    }
    func writeDeviceSpecific(_ value: UInt64, at offset: UInt64, width: Int) {}
    // The driver made buffers available on the queue, with `deviceLock` held, on the vCPU thread that told.
    func process(queue index: Int) {}
    // The driver set DRIVER_OK, with `deviceLock` held: the device may use the buffers it made available before.
    func driverReady() {}
    // The device starts over, with `deviceLock` held.
    func resetDeviceSpecific() {}

    // Whether work may use the queues: the driver set DRIVER_OK, and the machine is not torn down.
    var isDriverReady: Bool { status & Self.driverOK != 0 && !isStopped }

    // The vector a configuration change goes to, when the driver turned MSI-X on and gave it one; with `deviceLock`
    // held.
    var configurationMessageVector: UInt16? {
        configurationVector != Self.noVector && messageSignaledInterruptsEnabled ? configurationVector : nil
    }

    // Whether a configuration change interrupts the driver, by its MSI-X vector or by INTx and the ISR status; with
    // `deviceLock` held.
    var takesConfigurationChanges: Bool {
        configurationMessageVector != nil || (!messageSignaledInterruptsEnabled && readsInterruptStatus)
    }

    // Returns a chain to the driver and notifies it unless it asked not to be (2.7.7.2, 4.1.5.3), with `deviceLock`
    // held.
    func complete(_ chain: Virtqueue.Chain, written: Int, on index: Int) {
        complete([(chain, written)], on: index)
    }

    // Returns chains together, with one notification at most.
    func complete(_ chains: [(chain: Virtqueue.Chain, written: Int)], on index: Int) {
        guard !chains.isEmpty else { return }
        queues[index].putUsed(chains, in: memory)
        guard queues[index].needsNotification(in: memory) else { return }
        notify(vector: queues[index].vector, status: 1)
    }

    // Runs `body` with `deviceLock` held unless the device was reset since `resets` read so, or stopped; nil then.
    func unlessReset<Result>(since resets: Int, _ body: () throws -> Result) rethrows -> Result? {
        try deviceLock.withLock { self.resets == resets && !isStopped ? try body() : nil }
    }

    // The machine is torn down: once this returns the device writes no guest memory and raises no interrupt. A
    // subclass that works off the vCPU threads waits here for that work.
    func stop() {
        deviceLock.withLock { isStopped = true }
    }

    private func notify(vector: UInt16, status bit: UInt8) {
        guard !isQuiesced else {
            deferred.add(vector: vector, status: bit)
            return
        }
        if vector != Self.noVector, signal(vector: Int(vector)) { return }
        // With MSI-X off, the ISR status and INTx (4.1.4.5).
        if !messageSignaledInterruptsEnabled {
            interruptStatus |= bit
            raiseInterrupt(true)
        }
    }

    // MARK: - Saved state (ADR-0064)

    struct Notifications: Codable, Equatable, Sendable {
        var vectors: Set<UInt16> = []
        var status: UInt8 = 0

        mutating func add(vector: UInt16, status bit: UInt8) {
            vectors.insert(vector)
            status |= bit
        }
    }

    // What VIRTIO_PCI_CAP_PCI_CFG's window reaches.
    struct SavedAccess: Codable, Equatable, Sendable {
        var bar: UInt8
        var offset: UInt32
        var length: UInt32
    }

    // The transport's registers and queues, and the notifications that wait.
    struct TransportState: Codable, Equatable, Sendable {
        var function: PCIFunction.SavedState
        var deviceFeatureSelect: UInt32
        var driverFeatureSelect: UInt32
        var negotiatedFeatures: UInt64
        var status: UInt8
        var configurationVector: UInt16
        var configurationGeneration: UInt8
        var queueSelect: UInt16
        var queues: [Virtqueue.SavedState]
        var interruptStatus: UInt8
        var access: SavedAccess
        var deferred: Notifications
    }

    // With `deviceLock` held.
    func capturedTransport() -> TransportState {
        TransportState(
            function: capturedFunction(), deviceFeatureSelect: deviceFeatureSelect,
            driverFeatureSelect: driverFeatureSelect, negotiatedFeatures: negotiatedFeatures, status: status,
            configurationVector: configurationVector, configurationGeneration: configurationGeneration,
            queueSelect: queueSelect, queues: queues.map(\.saved), interruptStatus: interruptStatus,
            access: SavedAccess(bar: access.bar, offset: access.offset, length: access.length), deferred: deferred)
    }

    // With `deviceLock` held, into a device that has not run. It stays quiesced until `resume`.
    // Before FEATURES_OK the driver's features are only what it wrote, so queue flags go against the offered features.
    func restoreTransport(_ saved: TransportState, device: String) throws {
        try restoreFunction(saved.function)
        let vectors = queueSizes.count + 1
        let mapped = { (vector: UInt16) in vector == Self.noVector || Int(vector) < vectors }
        let featuresOK = saved.status & Self.featuresOK != 0
        guard saved.queues.count == queueSizes.count, !featuresOK || saved.negotiatedFeatures & ~offeredFeatures == 0,
            mapped(saved.configurationVector),
            saved.deferred.vectors.allSatisfy(mapped), saved.deferred.status & ~0b11 == 0,
            saved.interruptStatus & ~0b11 == 0
        else { throw DeviceState.invalid(device, "has a transport this device cannot have") }
        var restored: [Virtqueue] = []
        for (index, queue) in saved.queues.enumerated() {
            do {
                restored.append(
                    try Virtqueue(
                        restoring: queue, maximumSize: queueSizes[index], vectors: vectors,
                        features: featuresOK ? saved.negotiatedFeatures : offeredFeatures, in: memory))
            } catch {
                throw DeviceState.invalid(device, "has queue \(index) outside memory or of another shape")
            }
        }
        deviceFeatureSelect = saved.deviceFeatureSelect
        driverFeatureSelect = saved.driverFeatureSelect
        negotiatedFeatures = saved.negotiatedFeatures
        status = saved.status
        configurationVector = saved.configurationVector
        configurationGeneration = saved.configurationGeneration
        queueSelect = saved.queueSelect
        queues = restored
        interruptStatus = saved.interruptStatus
        access = (saved.access.bar, saved.access.offset, saved.access.length)
        deferred = saved.deferred
        isQuiesced = true
    }

    // No notification goes out from here until `resumeTransport`.
    func quiesceTransport() {
        deviceLock.withLock { isQuiesced = true }
    }

    // Sends what waited: a message for each vector, or the ISR bits and INTx with MSI-X off.
    func resumeTransport() {
        deviceLock.withLock {
            isQuiesced = false
            let waiting = deferred
            deferred = Notifications()
            for vector in waiting.vectors.sorted() {
                notify(vector: vector, status: waiting.status)
            }
        }
    }

    // MARK: - Reset

    override func resetDevice() {
        deviceLock.withLock { resetTransport() }
    }

    private func resetTransport() {
        deferred = Notifications()
        deviceFeatureSelect = 0
        driverFeatureSelect = 0
        negotiatedFeatures = 0
        status = 0
        configurationVector = Self.noVector
        queueSelect = 0
        queues = queueSizes.map(Virtqueue.init(maximumSize:))
        resets += 1
        interruptStatus = 0
        readsInterruptStatus = false
        raiseInterrupt(false)
        resetDeviceSpecific()
    }

    // MARK: - BAR

    override func readBAR(_ index: Int, at offset: UInt64, width: Int) -> UInt64 {
        if let value = readMessageTable(index, at: offset, width: width) { return value }
        guard index == 0, offset >= structuresOffset else { return 0 }
        let offset = offset - structuresOffset
        return deviceLock.withLock {
            switch offset {
            case Region.common..<Region.common + 0x40:
                return readCommon(at: offset - Region.common, width: width)
            case Region.interruptStatus:
                // Reading the ISR status clears it and deasserts INTx (4.1.4.5).
                let value = interruptStatus
                interruptStatus = 0
                readsInterruptStatus = readsInterruptStatus || isDriverReady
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
        guard index == 0, offset >= structuresOffset else { return }
        let offset = offset - structuresOffset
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
        switch offset {
        case 0x00: deviceFeatureSelect = UInt32(truncatingIfNeeded: value)
        case 0x08: driverFeatureSelect = UInt32(truncatingIfNeeded: value)
        case 0x0C where driverFeatureSelect < 2 && status & Self.featuresOK == 0:
            let shift = 32 * UInt64(driverFeatureSelect)
            negotiatedFeatures = negotiatedFeatures & ~(0xFFFF_FFFF << shift) | (value & 0xFFFF_FFFF) << shift
        case 0x10: configurationVector = mapped(UInt16(truncatingIfNeeded: value))
        case 0x14: writeStatus(UInt8(truncatingIfNeeded: value))
        case 0x16: queueSelect = UInt16(truncatingIfNeeded: value)
        case 0x1A: if let selected { queues[selected].vector = mapped(UInt16(truncatingIfNeeded: value)) }
        case 0x1C: if let selected, value & 1 != 0 { enable(selected) }
        case 0x18, 0x20, 0x24, 0x28, 0x2C, 0x30, 0x34:
            // The driver sets a queue's size and rings before it enables the queue, and not after (4.1.4.3.2).
            if let selected, !queues[selected].enabled { Self.configure(&queues[selected], value, at: offset) }
        default: break
        }
    }

    private static func configure(_ queue: inout Virtqueue, _ value: UInt64, at offset: UInt64) {
        func setHalf(_ field: inout UInt64, high: Bool) {
            field = high ? field & 0xFFFF_FFFF | value << 32 : field & ~0xFFFF_FFFF | value & 0xFFFF_FFFF
        }
        switch offset {
        case 0x18:
            // A power of 2, no larger than the device's (4.1.4.3.2).
            let size = UInt16(truncatingIfNeeded: value)
            if size > 0, size <= queue.maximumSize, size & (size - 1) == 0 { queue.size = size }
        case 0x20, 0x24: setHalf(&queue.descriptors, high: offset == 0x24)
        case 0x28, 0x2C: setHalf(&queue.driverArea, high: offset == 0x2C)
        default: setHalf(&queue.deviceArea, high: offset == 0x34)
        }
    }

    // A queue whose rings are not in memory stays disabled, and the device needs a reset.
    private func enable(_ index: Int) {
        guard queues[index].isInside(memory) else {
            needsReset()
            return
        }
        queues[index].enabled = true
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
            if acceptable {
                for index in queues.indices {
                    queues[index].allowsIndirect = negotiatedFeatures & Self.indirectDescriptors != 0
                    queues[index].usesEventIndex = negotiatedFeatures & Self.eventIndex != 0
                }
            } else {
                next &= ~Self.featuresOK
            }
        }
        let becomesReady = next & Self.driverOK != 0 && status & Self.driverOK == 0
        status = next
        if becomesReady { driverReady() }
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
        guard isDriverReady else { return }
        notify(vector: configurationVector, status: 2)
    }
}
