import Foundation
import Hypervisor
import Synchronization
import os

// A type 0 header, or type 1 for a bridge (PCI Local Bus 3.0, PCI-to-PCI Bridge 1.2, PCI Express Base 4.0, ch. 7).
class PCIFunction: @unchecked Sendable {
    // `configuration` and `bars` are guarded by `lock`; subclasses guard their own state.
    struct BAR {
        var size: UInt64
        var is64Bit: Bool
        // Reads have no side effects, so the guest may map it write-combined (PCI Local Bus 3.0, 6.2.5.1).
        var isPrefetchable = false
        var address: UInt64 = 0

        // The register's low bits: memory space, the type and whether it is prefetchable.
        var flags: UInt32 { (is64Bit ? 0b100 : 0) | (isPrefetchable ? 0b1000 : 0) }
    }

    // MSI-X (PCI Local Bus 3.0, 6.8.2): a table of messages and their pending bits, in one of the BARs.
    struct MessageTable {
        var bar: Int
        var table: UInt64
        var pending: UInt64
        var vectors: Int
    }

    // From its ID on, with a next pointer of 0; `writable` and `clearable` start at the same byte.
    struct Capability {
        var bytes: [UInt8]
        var writable: [UInt8]
        var clearable: [UInt8]

        init(_ bytes: [UInt8], writable: [UInt8] = [], clearable: [UInt8] = []) {
            self.bytes = bytes
            self.writable = writable
            self.clearable = clearable
        }

        // PCI Bus Power Management Interface 1.2, chapter 3: D0, D3hot, PME from both, No_Soft_Reset, no aux power.
        static let powerManagement = Capability(
            [0x01, 0] + AML.bytes(UInt16(0b01001 << 11 | 0b011)) + AML.bytes(UInt16(1 << 3)) + [0, 0],
            writable: [0, 0, 0, 0, 0b11, 0x01], clearable: [0, 0, 0, 0, 0, 0x80])

        // The same without PME, for a function that never wakes the system: PME_En and PME_Status stay 0 (3.2.4).
        static let powerManagementWithoutWake = Capability(
            [0x01, 0] + AML.bytes(UInt16(0b011)) + AML.bytes(UInt16(1 << 3)) + [0, 0], writable: [0, 0, 0, 0, 0b11])
    }

    enum PowerState: UInt8 {
        case d0 = 0
        case d3hot = 3
    }

    // A vector's message address and data, and whether it is masked, as it is after a reset.
    struct Message: Codable, Equatable, Sendable {
        var address: UInt64 = 0
        var data: UInt32 = 0
        var masked = true
    }

    let lock = NSLock()
    // Copies of Bus Master Enable and MSI-X Enable, so that doorbells never wait for the lock.
    private let busMaster = Atomic(false)
    private let messagesOn = Atomic(false)
    private var configuration = [UInt8](repeating: 0, count: 4096)
    private var initialConfiguration: [UInt8] = []
    // Bits of each register software may write, and those it clears by writing 1; BARs have their own rule.
    private var writable = [UInt8](repeating: 0, count: 4096)
    private var clearable = [UInt8](repeating: 0, count: 4096)
    let isBridge: Bool
    // Where the Power Management capability is, in a function that has one.
    private(set) var powerManagement: Int?
    // Sends a PM_PME message upstream (PCI Express Base 4.0, 5.3.3), once a port above connected it.
    private var powerEvent: (@Sendable () -> Void)?
    private var bars: [Int: BAR]
    private let interruptLine: @Sendable (Bool) -> Void
    private let messageTable: MessageTable?
    private var messages: [Message]
    private var pendingMessages: UInt64 = 0
    // The legacy interrupt's level as the function last drove it.
    private var lineLevel = false
    private let sendMessage: @Sendable (UInt64, UInt32) -> Void
    private static let messageCapability = 0x40
    private static let powerManagementID: UInt8 = 0x01
    static let powerLog = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")
    // A BAR access dropped while the function is in D3hot is logged once until it is back in D0.
    private let droppedAccessLogged = Atomic(false)
    // Where each of the function's own capabilities is in the configuration space, in the order it gave them.
    private(set) var capabilityOffsets: [Int] = []

    // `capabilities` follow MSI-X's; a bridge has the subsystem ID in a capability (PCI-to-PCI Bridge 1.2).
    init(
        vendor: UInt16, device: UInt16, classCode: UInt32, revision: UInt8 = 0, bridge: Bool = false,
        bars: [Int: BAR] = [:], messageTable: MessageTable? = nil, capabilities: [Capability] = [],
        interruptLine: @escaping @Sendable (Bool) -> Void = { _ in },
        sendMessage: @escaping @Sendable (UInt64, UInt32) -> Void = { _, _ in }
    ) {
        precondition(!bridge || bars.keys.allSatisfy { $0 < 2 })
        isBridge = bridge
        self.bars = bars
        self.interruptLine = interruptLine
        self.messageTable = messageTable
        self.sendMessage = sendMessage
        messages = [Message](repeating: Message(), count: messageTable?.vectors ?? 0)
        set16(0x00, vendor)
        set16(0x02, device)
        // Revision, then the class code in its three bytes.
        set32(0x08, classCode << 8 | UInt32(revision))
        // Interrupt pin A.
        configuration[0x3D] = 1
        // Command, cache line size, latency timer and interrupt line.
        for register in [0x04, 0x05, 0x0C, 0x0D, 0x3C] {
            writable[register] = 0xFF
        }
        if bridge {
            configuration[0x0E] = 1
            // Bus numbers, the memory window and Bridge Control; no I/O or prefetchable window.
            for register in 0x18...0x1B {
                writable[register] = 0xFF
            }
            writable.replaceSubrange(0x20..<0x24, with: [0xF0, 0xFF, 0xF0, 0xFF])
            writable[0x3E] = 0x7F
        } else {
            set16(0x2C, DeviceIdentifiers.pciSubsystem.vendor)
            set16(0x2E, DeviceIdentifiers.pciSubsystem.device)
        }
        // The status register lists capabilities when a subclass adds them.
        for (index, bar) in bars {
            set32(0x10 + index * 4, bar.flags)
        }
        defer { initialConfiguration = configuration }
        if let messageTable {
            precondition(messageTable.vectors <= 64)
            addCapability(
                at: Self.messageCapability,
                Capability(
                    [0x11, 0] + AML.bytes(UInt16(messageTable.vectors - 1))
                        + AML.bytes(UInt32(messageTable.table) | UInt32(messageTable.bar))
                        + AML.bytes(UInt32(messageTable.pending) | UInt32(messageTable.bar)),
                    // MSI-X Enable and Function Mask.
                    writable: [0, 0, 0, 0xC0]))
        }
        let subsystem =
            bridge
            ? [
                Capability(
                    [0x0D, 0, 0, 0] + AML.bytes(DeviceIdentifiers.pciSubsystem.vendor)
                        + AML.bytes(DeviceIdentifiers.pciSubsystem.device))
            ] : []
        var offset = Self.messageCapability + 12
        for capability in subsystem + capabilities {
            addCapability(at: offset, capability)
            if capability.bytes.first == Self.powerManagementID { powerManagement = offset }
            capabilityOffsets.append(offset)
            offset += (capability.bytes.count + 3) & ~3
        }
    }

    var memoryEnabled: Bool { lock.withLock { configuration[0x04] & 0b10 != 0 } }

    // D0 for a function without the Power Management capability.
    var powerState: PowerState { lock.withLock { currentPowerState } }

    // With `lock` held.
    private var currentPowerState: PowerState {
        guard let powerManagement else { return .d0 }
        return PowerState(rawValue: configuration[powerManagement + 4] & 0b11) ?? .d0
    }

    var busMasterEnabled: Bool { busMaster.load(ordering: .acquiring) }
    var messageSignaledInterruptsEnabled: Bool { messagesOn.load(ordering: .acquiring) }

    // A conventional reset: the configuration space as at power-on, unassigned BARs, masked messages, then the
    // device's own state.
    func reset() {
        lock.withLock {
            configuration = initialConfiguration
            for index in bars.keys { bars[index]?.address = 0 }
            messages = [Message](repeating: Message(), count: messages.count)
            pendingMessages = 0
            lineLevel = false
            publishFlags()
        }
        interruptLine(false)
        resetDevice()
    }

    // MARK: - Saved state (ADR-0064)

    struct SavedState: Codable, Equatable, Sendable {
        var configuration: Data
        var messages: [Message]
        var pendingMessages: UInt64
        var lineLevel: Bool
    }

    func capturedFunction() -> SavedState {
        lock.withLock {
            SavedState(
                configuration: Data(configuration), messages: messages, pendingMessages: pendingMessages,
                lineLevel: lineLevel)
        }
    }

    // Only what the guest can write may differ from this function's own header: the rest says what the function is.
    // The BARs decode where their registers say, and the line goes to its saved level again.
    func restoreFunction(_ saved: SavedState) throws {
        let name = "PCI function \(String(format: "%04x:%04x", get16(0x00), get16(0x02)))"
        guard saved.configuration.count == configuration.count, saved.messages.count == messages.count,
            saved.pendingMessages & ~Self.mask(of: messages.count) == 0
        else { throw DeviceState.invalid(name, "has a configuration space or MSI-X table of another size") }
        let level = try lock.withLock { () throws -> Bool in
            for (offset, byte) in saved.configuration.enumerated()
            where byte != initialConfiguration[offset] && !isGuestWritable(offset, byte) {
                throw DeviceState.invalid(name, "has \(byte) at offset \(offset) of its configuration space")
            }
            configuration = [UInt8](saved.configuration)
            messages = saved.messages
            pendingMessages = saved.pendingMessages
            updateBARs()
            publishFlags()
            lineLevel = saved.lineLevel && configuration[0x05] & 0b100 == 0 && !messagesEnabled
            return lineLevel
        }
        interruptLine(level)
    }

    private static func mask(of vectors: Int) -> UInt64 {
        vectors >= 64 ? .max : (1 << vectors) - 1
    }

    // As `writeConfiguration` takes them.
    private func isGuestWritable(_ offset: Int, _ byte: UInt8) -> Bool {
        if barRegisters.contains(offset) { return implementsBARRegister((offset - 0x10) / 4) }
        let changeable = writable[offset] | clearable[offset]
        guard byte & ~changeable == initialConfiguration[offset] & ~changeable else { return false }
        guard let powerManagement, offset == powerManagement + 4 else { return true }
        return PowerState(rawValue: byte & 0b11) != nil
    }

    // The BAR registers of the header: six for a function, two for a bridge.
    private var barRegisters: Range<Int> { 0x10..<(isBridge ? 0x18 : 0x28) }

    private func get16(_ offset: Int) -> UInt16 {
        UInt16(configuration[offset]) | UInt16(configuration[offset + 1]) << 8
    }

    func resetDevice() {}

    // The legacy interrupt, which stays deasserted while the function uses MSI-X.
    func raiseInterrupt(_ level: Bool) {
        let driven = lock.withLock {
            lineLevel = level && !(configuration[0x05] & 0b100 != 0 || messagesEnabled)
            return lineLevel
        }
        interruptLine(driven)
    }

    private var messagesEnabled: Bool {
        messageTable != nil && configuration[Self.messageCapability + 3] & 0x80 != 0
    }

    // With `lock` held.
    private func publishFlags() {
        busMaster.store(configuration[0x04] & 0b100 != 0, ordering: .releasing)
        messagesOn.store(messagesEnabled, ordering: .releasing)
    }

    private var messagesMasked: Bool {
        configuration[Self.messageCapability + 3] & 0x40 != 0
    }

    // False when MSI-X is off. The message goes out after the lock, so that nothing waits for another's send.
    func signal(vector: Int) -> Bool {
        let outcome = lock.withLock { () -> (enabled: Bool, message: Message?) in
            guard messagesEnabled, messages.indices.contains(vector) else { return (false, nil) }
            // A function in D3hot sends no interrupt; the message waits as a masked one does.
            guard !messagesMasked, !messages[vector].masked, currentPowerState == .d0 else {
                pendingMessages |= 1 << vector
                return (true, nil)
            }
            return (true, messages[vector])
        }
        if let message = outcome.message {
            sendMessage(message.address, message.data)
        }
        return outcome.enabled
    }

    // Sends what became pending while masked, once nothing masks it any more.
    private func sendPendingMessages() {
        guard messagesEnabled, !messagesMasked, currentPowerState == .d0 else { return }
        for vector in messages.indices where pendingMessages & 1 << vector != 0 && !messages[vector].masked {
            pendingMessages &= ~(1 << vector)
            sendMessage(messages[vector].address, messages[vector].data)
        }
    }

    // Nil for any other offset of the BAR, without the lock: a device's doorbells are there.
    func readMessageTable(_ index: Int, at offset: UInt64, width: Int) -> UInt64? {
        guard let messageTable, index == messageTable.bar, isInMessageTable(offset) else { return nil }
        return lock.withLock {
            let tableSize = UInt64(messageTable.vectors * 16)
            if offset >= messageTable.table, offset - messageTable.table < tableSize {
                let entry = Int(offset - messageTable.table) / 16
                let message = messages[entry]
                let words: [UInt32] = [
                    UInt32(truncatingIfNeeded: message.address), UInt32(truncatingIfNeeded: message.address >> 32),
                    message.data, message.masked ? 1 : 0,
                ]
                let word = Int(offset - messageTable.table) % 16 / 4
                let low = UInt64(words[word])
                return width == 8 && word % 2 == 0 ? low | UInt64(words[word + 1]) << 32 : low
            }
            if offset >= messageTable.pending, offset - messageTable.pending < 8 {
                return pendingMessages >> ((offset - messageTable.pending) * 8)
            }
            return nil
        }
    }

    // Applies a write to the table; false for any other offset of the BAR.
    func writeMessageTable(_ index: Int, _ value: UInt64, at offset: UInt64, width: Int) -> Bool {
        guard let messageTable, index == messageTable.bar, isInMessageTable(offset) else { return false }
        return lock.withLock {
            let tableSize = UInt64(messageTable.vectors * 16)
            if offset >= messageTable.pending, offset - messageTable.pending < 8 { return true }
            guard offset >= messageTable.table, offset - messageTable.table < tableSize else { return false }
            let entry = Int(offset - messageTable.table) / 16
            var words = (0..<width / 4).map { UInt32(truncatingIfNeeded: value >> ($0 * 32)) }
            var word = Int(offset - messageTable.table) % 16 / 4
            while !words.isEmpty, word < 4 {
                let part = words.removeFirst()
                switch word {
                case 0: messages[entry].address = messages[entry].address & ~0xFFFF_FFFF | UInt64(part)
                case 1: messages[entry].address = messages[entry].address & 0xFFFF_FFFF | UInt64(part) << 32
                case 2: messages[entry].data = part
                default: messages[entry].masked = part & 1 != 0
                }
                word += 1
            }
            sendPendingMessages()
            return true
        }
    }

    private func isInMessageTable(_ offset: UInt64) -> Bool {
        guard let messageTable else { return false }
        return (offset >= messageTable.table && offset - messageTable.table < UInt64(messageTable.vectors * 16))
            || (offset >= messageTable.pending && offset - messageTable.pending < 8)
    }

    // Every BAR the function has, which a reset or the driver never changes.
    var barSizes: [(index: Int, size: UInt64)] {
        lock.withLock { bars.map { ($0.key, $0.value.size) } }
    }

    // None while memory decoding is off, or in D3hot (PCI Bus Power Management Interface 1.2).
    var decodedBARs: [(index: Int, address: UInt64, size: UInt64)] {
        lock.withLock {
            guard configuration[0x04] & 0b10 != 0, currentPowerState == .d0 else { return [] }
            return bars.compactMap { index, bar in bar.address == 0 ? nil : (index, bar.address, bar.size) }
        }
    }

    // Every BAR that decodes on the bus, before any of them decodes at a new place, with the host's `decoding` held.
    func barsWillDecode(_ bars: [(address: UInt64, size: UInt64)]) {}

    // Configuration registers a subclass serves itself: nil leaves the access to the header and capabilities.
    func readDeviceConfiguration(at offset: Int, width: Int) -> UInt64? { nil }
    func writeDeviceConfiguration(_ value: UInt64, at offset: Int, width: Int) -> Bool { false }
    // After the header and capabilities took a write, outside the lock.
    func configurationWritten(_ value: UInt64, at offset: Int, width: Int) {}

    // The registers as the header and capabilities hold them, for a subclass that serves some itself.
    func storedConfiguration(at offset: Int, width: Int) -> UInt64 {
        lock.withLock {
            var value: UInt64 = 0
            for index in 0..<width where offset + index < configuration.count {
                value |= UInt64(configuration[offset + index]) << (8 * index)
            }
            return value
        }
    }

    func readConfiguration(at offset: Int, width: Int) -> UInt64 {
        if let value = readDeviceConfiguration(at: offset, width: width) { return value }
        return lock.withLock {
            var value: UInt64 = 0
            for index in 0..<width where offset + index < configuration.count {
                value |= UInt64(configuration[offset + index]) << (8 * index)
            }
            return value
        }
    }

    func writeConfiguration(_ value: UInt64, at offset: Int, width: Int) {
        if writeDeviceConfiguration(value, at: offset, width: width) { return }
        var powerWrite: String?
        let powerEvent = lock.withLock { () -> (@Sendable () -> Void)? in
            let wasSignaling = isSignalingPowerEvent
            let previousState = currentPowerState
            defer {
                // Each PMCSR write, for a suspend or resume that hangs (ADR-0178).
                if let powerManagement, offset < powerManagement + 6, offset + width > powerManagement + 4 {
                    let control = get16(powerManagement + 4)
                    let id = String(format: "%04x:%04x", get16(0), get16(2))
                    powerWrite =
                        "PCI \(id) PMCSR write \(String(format: "%04x", control)): D\(previousState.rawValue) to "
                        + "D\(currentPowerState.rawValue), PME_En \(control >> 8 & 1), PME_Status \(control >> 15 & 1)"
                }
            }
            for index in 0..<width where offset + index < configuration.count {
                let register = offset + index
                let byte = UInt8(truncatingIfNeeded: value >> (8 * index))
                if barRegisters.contains(register) {
                    // BAR registers of BARs the function lacks are hardwired to zero.
                    if implementsBARRegister((register - 0x10) / 4) { configuration[register] = byte }
                    continue
                }
                let old = configuration[register]
                var next = old & ~writable[register] | byte & writable[register]
                next &= ~(byte & clearable[register])
                // A power state the function lacks is not taken (PCI Bus Power Management Interface 1.2, 3.2.4).
                if let powerManagement, register == powerManagement + 4, PowerState(rawValue: next & 0b11) == nil {
                    next = next & ~0b11 | old & 0b11
                }
                configuration[register] = next
            }
            if barRegisters.contains(offset) {
                updateBARs()
            }
            publishFlags()
            if messageTable != nil,
                (offset..<offset + width).contains(Self.messageCapability + 3)
                    || (previousState != .d0 && currentPowerState == .d0)
            {
                sendPendingMessages()
            }
            // Setting PME_En while PME_Status is set signals as the status's own change does (3.2.4).
            return isSignalingPowerEvent && !wasSignaling ? self.powerEvent : nil
        }
        if let powerWrite {
            if powerState == .d0 { droppedAccessLogged.store(false, ordering: .relaxed) }
            Self.powerLog.notice("\(powerWrite, privacy: .public)")
        }
        powerEvent?()
        configurationWritten(value, at: offset, width: width)
    }

    // Every BAR the driver placed, decoding or not.
    var assignedBARs: [(index: Int, address: UInt64, size: UInt64)] {
        lock.withLock { bars.compactMap { index, bar in bar.address == 0 ? nil : (index, bar.address, bar.size) } }
    }

    // An access to a BAR that does not decode, which the host drops: logged once per stay in D3hot.
    func droppedAccess(_ kind: String, bar index: Int, at offset: UInt64) {
        let state = powerState
        guard state == .d3hot, !droppedAccessLogged.exchange(true, ordering: .relaxed) else { return }
        Self.powerLog.notice(
            "PCI \(self.identity, privacy: .public) in D3hot dropped a \(kind, privacy: .public) of BAR \(index) at \(offset)"
        )
    }

    private var identity: String {
        String(format: "%04x:%04x", storedConfiguration(at: 0, width: 2), storedConfiguration(at: 2, width: 2))
    }

    // MARK: - Power management events

    // PME_En, which the driver sets for the function to wake the system.
    var powerEventEnabled: Bool {
        lock.withLock {
            guard let powerManagement else { return false }
            return configuration[powerManagement + 5] & 0x01 != 0
        }
    }

    // With `lock` held: PME_Status and PME_En both set.
    private var isSignalingPowerEvent: Bool {
        guard let powerManagement else { return false }
        return configuration[powerManagement + 5] & 0x81 == 0x81
    }

    // A wake event (PCI Bus Power Management Interface 1.2, 3.2.4); true when a PM_PME message went out.
    @discardableResult
    func signalPowerEvent() -> Bool {
        let sends = lock.withLock { () -> (@Sendable () -> Void)? in
            guard let powerManagement else { return nil }
            let wasSignaling = isSignalingPowerEvent
            configuration[powerManagement + 5] |= 0x80
            return isSignalingPowerEvent && !wasSignaling ? powerEvent ?? {} : nil
        }
        sends?()
        return sends != nil
    }

    // Where the function's PM_PME messages go: the port above it.
    func sendPowerEvents(to upstream: @escaping @Sendable () -> Void) {
        lock.withLock { powerEvent = upstream }
    }

    // A 64-bit BAR takes the register after its own for the upper half of the address.
    private func implementsBARRegister(_ index: Int) -> Bool {
        bars[index] != nil || bars[index - 1]?.is64Bit == true
    }

    // Applies what the firmware wrote to the BARs: all ones asks for the size, anything else is an address.
    private func updateBARs() {
        for (index, bar) in bars {
            let offset = 0x10 + index * 4
            let low = UInt64(get32(offset))
            let high = bar.is64Bit ? UInt64(get32(offset + 4)) : 0
            let mask = ~(bar.size - 1)
            var address = (high << 32 | low) & ~0xF & mask
            if !bar.is64Bit { address &= 0xFFFF_FFFF }
            bars[index]?.address = address
            set32(offset, UInt32(truncatingIfNeeded: address) | bar.flags)
            if bar.is64Bit {
                set32(offset + 4, UInt32(truncatingIfNeeded: address >> 32))
            }
        }
    }

    func readBAR(_ index: Int, at offset: UInt64, width: Int) -> UInt64 { 0 }
    func writeBAR(_ index: Int, _ value: UInt64, at offset: UInt64, width: Int) {}

    // Capabilities, chained through their next pointers.
    private func addCapability(at offset: Int, _ capability: Capability) {
        let bytes = capability.bytes
        configuration.replaceSubrange(offset..<offset + bytes.count, with: bytes)
        writable.replaceSubrange(offset..<offset + capability.writable.count, with: capability.writable)
        clearable.replaceSubrange(offset..<offset + capability.clearable.count, with: capability.clearable)
        configuration[0x06] |= 0x10
        if configuration[0x34] == 0 {
            configuration[0x34] = UInt8(offset)
        } else {
            var last = Int(configuration[0x34])
            while configuration[last + 1] != 0 { last = Int(configuration[last + 1]) }
            configuration[last + 1] = UInt8(offset)
        }
    }

    func set16(_ offset: Int, _ value: UInt16) {
        configuration[offset] = UInt8(value & 0xFF)
        configuration[offset + 1] = UInt8(value >> 8)
    }

    func set32(_ offset: Int, _ value: UInt32) {
        for index in 0..<4 { configuration[offset + index] = UInt8(truncatingIfNeeded: value >> (8 * index)) }
    }

    func get32(_ offset: Int) -> UInt32 {
        (0..<4).reduce(0) { $0 | UInt32(configuration[offset + $1]) << (8 * $1) }
    }
}

// The host bridge and its enhanced configuration space (ECAM), as QEMU's virt machine has them.
final class PCIHost: MMIODevice, Resettable, @unchecked Sendable {
    // `functions` is set at creation and read-only after it.
    let base = MemoryMap.pciConfiguration
    let size = MemoryMap.pciConfigurationSize
    let functions: [Int: any PCIFunction & StatefulDevice]
    // Where each BAR decodes, read without a lock, so that doorbells of different queues never wait for each other.
    private let windows: [Window]
    // Serializes `decode`, so that the last of two concurrent configuration writes stores what both left.
    private let decoding = Mutex(())

    private final class Window: Sendable {
        let function: any PCIFunction & StatefulDevice
        let index: Int
        let size: UInt64
        // 0 while the BAR does not decode.
        let address = Atomic<UInt64>(0)

        init(function: any PCIFunction & StatefulDevice, index: Int, size: UInt64) {
            self.function = function
            self.index = index
            self.size = size
        }
    }

    // Functions by device number on bus 0, from 1 on; device 0 is the host bridge.
    init(devices: [Int: any PCIFunction & StatefulDevice]) {
        precondition(devices.keys.allSatisfy { (1..<32).contains($0) })
        functions = devices.merging([0: HostBridge()]) { $1 }
        let below: [any PCIFunction & StatefulDevice] = functions.values.compactMap { ($0 as? PCIRootPort)?.below }
        windows = (Array(functions.values) + below).flatMap { function in
            function.barSizes.map { Window(function: function, index: $0.index, size: $0.size) }
        }
    }

    func reset() {
        for function in functions.values {
            function.reset()
        }
        decode()
    }

    struct SavedState: Codable, Equatable, Sendable {
        var functions: [Int: DeviceState]
    }

    func capture() throws -> DeviceState {
        .pciHost(SavedState(functions: try functions.mapValues { try $0.capture() }))
    }

    func restore(_ saved: DeviceState) throws {
        guard case .pciHost(let saved) = saved else { throw DeviceState.mismatch("the PCI host", saved) }
        guard Set(saved.functions.keys) == Set(functions.keys) else {
            throw DeviceState.invalid(
                "the PCI host",
                "had functions at \(saved.functions.keys.sorted()) and has them at \(functions.keys.sorted())")
        }
        for (slot, function) in functions {
            try saved.functions[slot].map(function.restore)
        }
        decode()
    }

    // A function's placed BAR that `address` falls in although it does not decode; read only for accesses nothing
    // took, for the log.
    func undecodedTarget(_ address: UInt64) -> (PCIFunction, (index: Int, offset: UInt64))? {
        for window in windows {
            for bar in window.function.assignedBARs where bar.index == window.index {
                if address >= bar.address, address - bar.address < bar.size {
                    return (window.function, (bar.index, address - bar.address))
                }
            }
        }
        return nil
    }

    // The function and BAR that `address` falls in.
    func target(_ address: UInt64) -> (PCIFunction, (index: Int, offset: UInt64))? {
        for window in windows {
            let base = window.address.load(ordering: .acquiring)
            if base != 0, address >= base, address - base < window.size {
                return (window.function, (window.index, address - base))
            }
        }
        return nil
    }

    // The order is `decoding`, a function's lock, then what `barsWillDecode` takes: nothing takes them the other way.
    private func decode() {
        decoding.withLock { _ in
            var decoded: [(function: PCIFunction, bars: [(index: Int, address: UInt64, size: UInt64)])] = []
            for function in functions.values {
                decoded.append((function, function.decodedBARs))
                guard let port = function as? PCIRootPort else { continue }
                decoded.append((port.below, port.below.decodedBARs.filter { port.forwards($0.address, size: $0.size) }))
            }
            let bars = decoded.flatMap { $0.bars.map { (address: $0.address, size: $0.size) } }
            for entry in decoded { entry.function.barsWillDecode(bars) }
            for entry in decoded { set(entry.bars, of: entry.function) }
        }
    }

    private func set(_ decoded: [(index: Int, address: UInt64, size: UInt64)], of function: PCIFunction) {
        for window in windows where window.function === function {
            let address = decoded.first { $0.index == window.index }?.address ?? 0
            window.address.store(address, ordering: .releasing)
        }
    }

    func read(at offset: UInt64, width: Int) -> UInt64 {
        guard let (function, register) = function(at: offset) else { return width == 8 ? .max : (1 << (width * 8)) - 1 }
        return function.readConfiguration(at: register, width: width)
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        guard let (function, register) = function(at: offset) else { return }
        function.writeConfiguration(value, at: register, width: width)
        decode()
    }

    // Bus 0, or the secondary bus of a root port, whose one function is device 0 (PCI Express Base 4.0, 7.3.1).
    private func function(at offset: UInt64) -> (PCIFunction, Int)? {
        let bus = Int((offset >> 20) & 0xFF)
        let device = Int((offset >> 15) & 0x1F)
        let function = (offset >> 12) & 0x7
        guard function == 0 else { return nil }
        let register = Int(offset & 0xFFF)
        guard bus != 0 else { return functions[device].map { ($0, register) } }
        guard device == 0,
            let port = functions.values.lazy.compactMap({ $0 as? PCIRootPort }).first(where: { $0.secondaryBus == bus })
        else { return nil }
        return (port.below, register)
    }
}

// The host bridge, device 0, which has nothing but its header.
final class HostBridge: PCIFunction, StatefulDevice, @unchecked Sendable {
    init() {
        super.init(
            vendor: DeviceIdentifiers.hostBridge.vendor, device: DeviceIdentifiers.hostBridge.device,
            classCode: 0x06_0000)
    }

    func capture() -> DeviceState {
        .hostBridge(capturedFunction())
    }

    func restore(_ saved: DeviceState) throws {
        guard case .hostBridge(let saved) = saved else { throw DeviceState.mismatch("the PCI host bridge", saved) }
        try restoreFunction(saved)
    }
}

// A memory window that the firmware assigns BARs in, which holds nothing of its own: the 32-bit one, or the 64-bit one
// above RAM that a machine with the accelerated GPU has (ADR-0193).
final class PCIMemoryWindow: MMIODevice {
    let base: UInt64
    let size: UInt64
    let host: PCIHost

    init(host: PCIHost, base: UInt64 = MemoryMap.pciMemory, size: UInt64 = MemoryMap.pciMemorySize) {
        self.host = host
        self.base = base
        self.size = size
    }

    func read(at offset: UInt64, width: Int) -> UInt64 {
        guard let (function, register) = host.target(base + offset) else {
            host.undecodedTarget(base + offset).map { $0.0.droppedAccess("read", bar: $0.1.index, at: $0.1.offset) }
            return 0
        }
        return function.readBAR(register.index, at: register.offset, width: width)
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        guard let (function, register) = host.target(base + offset) else {
            host.undecodedTarget(base + offset).map { $0.0.droppedAccess("write", bar: $0.1.index, at: $0.1.offset) }
            return
        }
        function.writeBAR(register.index, value, at: register.offset, width: width)
    }

    func capture() -> DeviceState {
        .stateless
    }

    func restore(_ saved: DeviceState) throws {
        guard saved == .stateless else { throw DeviceState.mismatch("the PCI memory window", saved) }
    }
}

// The device numbers of a machine's PCI functions. Each stays whether the devices before it are there or not, so
// that a guest finds its devices where they were on the previous start, with or without a display or a network
// (ADR-0042).
struct PCISlots {
    // The USB controller, or the root port above it (ADR-0178).
    static let usb = 1
    // Bus 0 has 32 device numbers: the host bridge, the USB controller, the disks, the display, the network and the
    // file system, which came last so that the others kept their numbers (ADR-0043), then a Linux guest's socket
    // device, console and entropy device (ADR-0187, ADR-0223, ADR-0227).
    static let diskLimit = 27
    let diskCount: Int
    let hasSocket: Bool
    let hasConsole: Bool
    let hasEntropy: Bool

    // Nil for more disks than the bus has room for.
    init?(diskCount: Int, socket: Bool = false, console: Bool = false, entropy: Bool = false) {
        guard diskCount <= Self.diskLimit - [socket, console, entropy].filter(\.self).count else { return nil }
        self.diskCount = diskCount
        hasSocket = socket
        hasConsole = console
        hasEntropy = entropy
    }

    func disk(_ index: Int) -> Int { 2 + index }
    var display: Int { 2 + diskCount }
    var network: Int { 3 + diskCount }
    var fileSystem: Int { 4 + diskCount }
    var socket: Int? { hasSocket ? 5 + diskCount : nil }
    var console: Int? { hasConsole ? 5 + diskCount + (hasSocket ? 1 : 0) : nil }
    var entropy: Int? { hasEntropy ? 5 + diskCount + [hasSocket, hasConsole].filter(\.self).count : nil }
}

// Wired OR of the functions on each line (PCI Local Bus 3.0, 2.2.6); device 0 below a port takes the port's pin.
final class PCILegacyLines: Sendable {
    private let asserted = Mutex<[UInt32: Set<Int>]>([:])
    private let drive: @Sendable (UInt32, Bool) -> Void

    init(drive: @escaping @Sendable (UInt32, Bool) -> Void) {
        self.drive = drive
    }

    func line(forSlot slot: Int, below: Bool = false) -> @Sendable (Bool) -> Void {
        let line = PCIInterrupts.line(forSlot: slot)
        let source = below ? 32 + slot : slot
        return { [self] level in
            asserted.withLock { asserted in
                if level {
                    asserted[line, default: []].insert(source)
                } else {
                    asserted[line]?.remove(source)
                }
                drive(line, !(asserted[line]?.isEmpty ?? true))
            }
        }
    }
}

// The legacy interrupt of the device in `slot`, swizzled onto four GIC lines as QEMU's virt machine does.
enum PCIInterrupts {
    static let first: UInt32 = 3

    static func line(forSlot slot: Int) -> UInt32 {
        first + UInt32(slot % 4)
    }
}
