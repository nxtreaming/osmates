import Foundation
import OSMatesDomain
import OSMatesTPM

// A TPM 2.0's FIFO interface (TCG PC Client Platform TPM Profile 6.3, 6.5); commands run off the vCPU threads.
final class TPMInterface: TPMDevice, @unchecked Sendable {
    // `state` is guarded by `lock`.
    let base = MemoryMap.tpm
    let size = MemoryMap.tpmSize
    let kind = TPMInterfaceKind.fifo
    private let tpm: any TrustedPlatformModule
    private let queue = DispatchQueue(label: "com.osmates.tpm")
    private let lock = NSLock()
    private var state = State()

    enum Phase: String, Codable, Sendable {
        case idle, ready, reception, execution, completion
    }

    private struct State {
        var active: Int?
        var requests: Set<Int> = []
        var seized: Set<Int> = []
        var interruptEnable = [UInt32](repeating: 0, count: 5)
        var phase = Phase.idle
        var buffer = Data()
        var offset = 0
        // Numbers the commands, so that the result of one that was aborted is dropped.
        var command = 0
        var executing = 0

        init(command: Int = 0, executing: Int = 0) {
            self.command = command
            self.executing = executing
        }
    }

    private enum Access {
        static let establishment: UInt8 = 1 << 0
        static let requestUse: UInt8 = 1 << 1
        static let pendingRequest: UInt8 = 1 << 2
        static let seize: UInt8 = 1 << 3
        static let beenSeized: UInt8 = 1 << 4
        static let activeLocality: UInt8 = 1 << 5
        static let registerValid: UInt8 = 1 << 7
    }

    private enum Status {
        static let responseRetry: UInt32 = 1 << 1
        static let selfTestDone: UInt32 = 1 << 2
        static let expect: UInt32 = 1 << 3
        static let dataAvailable: UInt32 = 1 << 4
        static let go: UInt32 = 1 << 5
        static let commandReady: UInt32 = 1 << 6
        static let valid: UInt32 = 1 << 7
        static let commandCancel: UInt32 = 1 << 24
        static let familyTPM2: UInt32 = 1 << 26
    }

    // A FIFO interface for TPM 2.0 with every locality and 64-byte transfers, which cannot switch to CRB.
    private static let interfaceIdentifier: UInt32 = 1 << 8 | 3 << 11 | 1 << 13 | 1 << 19
    // The PTP FIFO interface version, 64-byte transfers, a dynamic burst count and no interrupts.
    private static let interfaceCapability: UInt32 = 3 << 28 | 3 << 9

    init(tpm: any TrustedPlatformModule) {
        self.tpm = tpm
    }

    // The TPM starts over in `restartTPM`, since a damaged state has to stop the reset.
    func reset() {
        lock.withLock {
            state.command += 1
            state = State(command: state.command, executing: state.executing)
        }
    }

    func restartTPM() throws {
        try tpm.restart()
    }

    var isExecuting: Bool {
        lock.withLock { state.executing > 0 }
    }

    // MARK: - Saved state (ADR-0064)

    // The FIFO's localities, phase and buffer, and libtpms' volatile state, which a restored machine's TPM starts
    // with. The machine waits for a command under way first, and takes the save between commands.
    struct SavedState: Codable, Equatable, Sendable {
        var active: Int?
        var requests: [Int]
        var seized: [Int]
        var interruptEnable: [UInt32]
        var phase: Phase
        var buffer: Data
        var offset: Int
        var volatileState: Data
    }

    func capture() throws -> DeviceState {
        let fifo = lock.withLock { state }
        guard fifo.executing == 0, fifo.phase != .execution else {
            throw HypervisorError.snapshotFailed("the TPM is still executing a command")
        }
        return .tpm(
            SavedState(
                active: fifo.active, requests: fifo.requests.sorted(), seized: fifo.seized.sorted(),
                interruptEnable: fifo.interruptEnable, phase: fifo.phase, buffer: fifo.buffer, offset: fifo.offset,
                volatileState: try tpm.volatileState()))
    }

    // libtpms took the volatile state when the TPM started; this is the FIFO's.
    func restore(_ saved: DeviceState) throws {
        guard case .tpm(let saved) = saved else { throw DeviceState.mismatch("the TPM", saved) }
        let localities = 0..<5
        guard saved.active.map(localities.contains) ?? true, saved.requests.allSatisfy(localities.contains),
            saved.seized.allSatisfy(localities.contains), saved.interruptEnable.count == 5, saved.phase != .execution,
            saved.buffer.count <= tpm.bufferSize, (0...tpm.bufferSize).contains(saved.offset),
            saved.phase != .completion || saved.offset <= saved.buffer.count
        else { throw DeviceState.invalid("the TPM", "has a FIFO interface in a state it cannot be in") }
        lock.withLock {
            state = State()
            state.active = saved.active
            state.requests = Set(saved.requests)
            state.seized = Set(saved.seized)
            state.interruptEnable = saved.interruptEnable
            state.phase = saved.phase
            state.buffer = saved.buffer
            state.offset = saved.offset
        }
    }

    func drain() {
        queue.sync {}
    }

    func stop() {
        tpm.stop()
    }

    // MARK: - Registers

    func read(at offset: UInt64, width: Int) -> UInt64 {
        let locality = Int(offset >> 12)
        let register = Int(offset & 0xFFF)
        return lock.withLock {
            switch register {
            case 0x00:
                return UInt64(access(of: locality))
            case 0x08..<0x0C:
                return field(UInt64(state.interruptEnable[locality]), at: register - 0x08, width: width)
            case 0x14..<0x18:
                return field(UInt64(Self.interfaceCapability), at: register - 0x14, width: width)
            case 0x18..<0x1C:
                guard state.active == locality else { return UInt64.max >> (64 - width * 8) }
                return field(UInt64(status(width: width)), at: register - 0x18, width: width)
            case 0x24..<0x28, 0x80..<0xC0:
                guard state.active == locality else { return UInt64.max >> (64 - width * 8) }
                return readData(width)
            case 0x30..<0x34:
                return field(UInt64(Self.interfaceIdentifier), at: register - 0x30, width: width)
            case 0xF00..<0xF04:
                return field(UInt64(DeviceIdentifiers.tpmDeviceAndVendor), at: register - 0xF00, width: width)
            case 0xF04:
                return 1
            default:
                return 0
            }
        }
    }

    func write(_ value: UInt64, at offset: UInt64, width: Int) {
        let locality = Int(offset >> 12)
        let register = Int(offset & 0xFFF)
        lock.withLock {
            switch register {
            case 0x00:
                writeAccess(UInt8(truncatingIfNeeded: value), locality: locality)
            case 0x08 where width == 4:
                state.interruptEnable[locality] = UInt32(truncatingIfNeeded: value)
            case 0x18..<0x1C where state.active == locality:
                writeStatus(UInt32(truncatingIfNeeded: value) << ((register - 0x18) * 8), locality: locality)
            case 0x24..<0x28, 0x80..<0xC0:
                if state.active == locality { writeData(value, width: width) }
            default:
                break
            }
        }
    }

    private func field(_ value: UInt64, at byte: Int, width: Int) -> UInt64 {
        let shifted = value >> (byte * 8)
        return width >= 8 ? shifted : shifted & ((1 << (width * 8)) - 1)
    }

    // MARK: - Localities

    private func access(of locality: Int) -> UInt8 {
        var access = Access.registerValid | Access.establishment
        if state.active == locality { access |= Access.activeLocality }
        if state.requests.contains(locality) { access |= Access.requestUse }
        if state.seized.contains(locality) { access |= Access.beenSeized }
        if state.requests.contains(where: { $0 != locality }) { access |= Access.pendingRequest }
        return access
    }

    private func writeAccess(_ value: UInt8, locality: Int) {
        if value & Access.beenSeized != 0 {
            state.seized.remove(locality)
        }
        if value & Access.seize != 0 {
            if let active = state.active, active < locality {
                state.seized.insert(active)
                activate(locality)
            } else if state.active == nil {
                activate(locality)
            }
            return
        }
        if value & Access.activeLocality != 0 {
            if state.active == locality {
                // The highest locality that asked gets the TPM next.
                activate(state.requests.max())
            } else {
                state.requests.remove(locality)
            }
        }
        if value & Access.requestUse != 0, state.active != locality {
            if state.active == nil {
                activate(locality)
            } else {
                state.requests.insert(locality)
            }
        }
    }

    // A change of locality abandons the command of the one that had the TPM.
    private func activate(_ locality: Int?) {
        if state.active != locality {
            abort()
            state.phase = .idle
        }
        state.active = locality
        if let locality { state.requests.remove(locality) }
    }

    // MARK: - Status and data

    private func status(width: Int) -> UInt32 {
        var status = Status.familyTPM2 | Status.selfTestDone
        var burst: Int
        switch state.phase {
        case .idle:
            burst = 0
        case .ready:
            status |= Status.commandReady
            burst = tpm.bufferSize
        case .reception:
            status |= Status.valid | (expectsMore ? Status.expect : 0)
            burst = tpm.bufferSize - state.buffer.count
        case .execution:
            status |= Status.valid
            burst = 0
        case .completion:
            status |= Status.valid | (state.offset < state.buffer.count ? Status.dataAvailable : 0)
            burst = state.buffer.count - state.offset
        }
        // A byte read of the burst count must not see 0x100 bytes as none.
        if width == 1 { burst = min(burst, 0xFF) }
        return status | UInt32(min(burst, 0xFFFF)) << 8
    }

    // The command's size field says when it is whole (TPM 2.0 Part 1, 18.2).
    private var expectsMore: Bool {
        guard state.buffer.count >= 6 else { return true }
        let size = state.buffer[2..<6].reduce(0) { $0 << 8 | Int($1) }
        return state.buffer.count < size
    }

    private func writeStatus(_ value: UInt32, locality: Int) {
        if value & Status.commandCancel != 0, state.phase == .execution {
            tpm.cancel()
        }
        if value & Status.commandReady != 0 {
            switch state.phase {
            case .idle, .completion:
                state.phase = .ready
                state.buffer = Data()
            // An abandoned command leaves the TPM ready for the next, as drivers write commandReady once.
            case .reception, .execution:
                abort()
                state.phase = .ready
            case .ready:
                state.buffer = Data()
            }
        }
        if value & Status.go != 0, state.phase == .reception, !expectsMore {
            execute(locality: locality)
        }
        if value & Status.responseRetry != 0, state.phase == .completion {
            state.offset = 0
        }
    }

    private func writeData(_ value: UInt64, width: Int) {
        guard state.phase == .ready || state.phase == .reception else { return }
        state.phase = .reception
        for index in 0..<width where expectsMore && state.buffer.count < tpm.bufferSize {
            state.buffer.append(UInt8(truncatingIfNeeded: value >> (index * 8)))
        }
    }

    private func readData(_ width: Int) -> UInt64 {
        var value: UInt64 = 0
        for index in 0..<width {
            var byte: UInt8 = 0xFF
            if state.phase == .completion, state.offset < state.buffer.count {
                byte = state.buffer[state.offset]
                state.offset += 1
            }
            value |= UInt64(byte) << (index * 8)
        }
        return value
    }

    // MARK: - Execution

    private func execute(locality: Int) {
        state.phase = .execution
        state.command += 1
        state.executing += 1
        let command = state.buffer
        let number = state.command
        queue.async { [self] in
            let response = tpm.execute(command, locality: UInt8(locality))
            lock.withLock {
                state.executing -= 1
                guard state.command == number, state.phase == .execution else { return }
                state.buffer = response
                state.offset = 0
                state.phase = .completion
            }
        }
    }

    private func abort() {
        if state.phase == .execution {
            tpm.cancel()
        }
        state.command += 1
        state.buffer = Data()
        state.offset = 0
    }
}

// What the interface needs of a TPM 2.0: libtpms in the worker, a stand-in in tests.
protocol TrustedPlatformModule: Sendable {
    var bufferSize: Int { get }
    func execute(_ command: Data, locality: UInt8) -> Data
    func volatileState() throws -> Data
    func cancel()
    func restart() throws
    func stop()
}

extension TPM: TrustedPlatformModule {}

extension TPM.SaveFailure {
    var pauseReason: PauseReason {
        isVolumeFull ? .volumeFull(path: path) : .tpmStateUnsaved(path: path, reason: reason)
    }
}
