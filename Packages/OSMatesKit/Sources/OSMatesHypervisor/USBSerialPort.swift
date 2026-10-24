import Darwin
import Foundation
import Synchronization

// A USB 2.0 serial port of the CDC Abstract Control Model (CDC 1.2, and PSTN 1.2 whose section numbers these are),
// which Windows serves with usbser.sys and Linux with cdc_acm. Its far end is a stream socket in the host, and V.24's
// signals tell the ends about each other: the guest raises DTR while a program waits at the port, and the port
// raises DCD and DSR while a host process is connected.
final class USBSerialPort: USBDevice, @unchecked Sendable {
    // `state` and `wake` are guarded by `lock`.
    // Bytes waiting in either direction before the port takes no more.
    static let bufferLimit = 1 << 20
    private static let bulkIn: UInt8 = 0x81
    private static let bulkOut: UInt8 = 0x02
    private static let notification: UInt8 = 0x83
    private static let communicationsInterface: UInt16 = 0
    // 115200 bits a second, 8 data bits, no parity, 1 stop bit (Table 17); bytes move at USB's pace whatever is set.
    private static let defaultLineCoding = Data(le(UInt32(115_200)) + [0, 0, 8])

    let speed = USBSpeed.high
    let id: USBDeviceID
    private let serial: String
    private let lock = NSCondition()
    private var state = State()
    private var wake: (@Sendable () -> Void)?

    private struct State {
        var standard = USBStandardRequests()
        var lineCoding = USBSerialPort.defaultLineCoding
        var terminalReady = false
        // DTR rose after the last connection ended: a program waits for the next one.
        var waiting = false
        var link: Link?
        var notifications: [Data] = []
        var toGuest = ByteQueue()
        var fromGuest = Data()
    }

    // Bytes in the order they came, taken from the front without moving the rest: the guest takes 4 KiB at a time
    // from up to 1 MiB.
    struct ByteQueue {
        private var chunks: [Data] = []
        private var offset = 0
        private(set) var count = 0

        var isEmpty: Bool { count == 0 }

        mutating func append(_ data: Data) {
            guard !data.isEmpty else { return }
            chunks.append(data)
            count += data.count
        }

        mutating func take(upTo length: Int) -> Data {
            var taken = Data(capacity: min(length, count))
            while taken.count < length, let first = chunks.first {
                let part = min(length - taken.count, first.count - offset)
                taken.append(first[(first.startIndex + offset)..<(first.startIndex + offset + part)])
                offset += part
                if offset == first.count {
                    chunks.removeFirst()
                    offset = 0
                }
            }
            count -= taken.count
            return taken
        }
    }

    // A connection's socket, closed once both threads that use it are done with it.
    private final class Link: Sendable {
        let socket: Int32
        private let users = Mutex(2)

        init(socket: Int32) {
            self.socket = socket
        }

        func release() {
            if users.withLock({ users in
                users -= 1
                return users
            }) == 0 {
                close(socket)
            }
        }
    }

    init(serial: String, id: USBDeviceID = DeviceIdentifiers.serialPort) {
        self.serial = serial
        self.id = id
    }

    func connect(wake: @escaping @Sendable () -> Void) {
        lock.withLock { self.wake = wake }
    }

    func reset() {
        lock.withLock {
            end(notifying: false)
            state = State()
        }
    }

    // The host end of a new connection to the program waiting at the port.
    func open() throws -> FileHandle {
        var sockets: [Int32] = [-1, -1]
        guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else {
            throw HypervisorError.guestAgentUnreachable(String(cString: strerror(errno)))
        }
        // Writes to a host process that has gone fail rather than raise SIGPIPE.
        var on: Int32 = 1
        setsockopt(sockets[1], SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        // A message is up to 1 MiB; the default of 8 KiB would hand it over in over a hundred pieces.
        var size = Int32(Self.bufferLimit)
        for socket in sockets {
            setsockopt(socket, SOL_SOCKET, SO_SNDBUF, &size, socklen_t(MemoryLayout<Int32>.size))
            setsockopt(socket, SOL_SOCKET, SO_RCVBUF, &size, socklen_t(MemoryLayout<Int32>.size))
        }
        lock.lock()
        guard state.standard.configuration != 0, state.waiting, state.link == nil else {
            lock.unlock()
            close(sockets[0])
            close(sockets[1])
            throw HypervisorError.guestAgentUnreachable("no program in the guest waits at its serial port")
        }
        let link = Link(socket: sockets[1])
        state.waiting = false
        state.link = link
        state.toGuest = ByteQueue()
        state.fromGuest = Data()
        Self.notify(&state.notifications, connected: true)
        let wake = self.wake
        lock.unlock()
        let toGuest = Thread { [self] in pumpToGuest(link) }
        toGuest.name = "Serial port in"
        toGuest.qualityOfService = .userInitiated
        toGuest.start()
        let fromGuest = Thread { [self] in pumpFromGuest(link) }
        fromGuest.name = "Serial port out"
        fromGuest.qualityOfService = .userInitiated
        fromGuest.start()
        wake?()
        return FileHandle(fileDescriptor: sockets[0], closeOnDealloc: true)
    }

    // What the host process writes, until it hangs up.
    private func pumpToGuest(_ link: Link) {
        defer { link.release() }
        var buffer = [UInt8](repeating: 0, count: 1 << 16)
        while true {
            let count = read(link.socket, &buffer, buffer.count)
            if count < 0, errno == EINTR { continue }
            guard count > 0 else { break }
            lock.lock()
            while state.link === link, state.toGuest.count >= Self.bufferLimit {
                lock.wait()
            }
            guard state.link === link else {
                lock.unlock()
                return
            }
            state.toGuest.append(Data(buffer.prefix(count)))
            let wake = self.wake
            lock.unlock()
            wake?()
        }
        let wake: (@Sendable () -> Void)? = lock.withLock {
            guard state.link === link else { return nil }
            end(notifying: true)
            return self.wake
        }
        wake?()
    }

    // What the guest sends, to the host process.
    private func pumpFromGuest(_ link: Link) {
        defer { link.release() }
        while true {
            lock.lock()
            while state.link === link, state.fromGuest.isEmpty {
                lock.wait()
            }
            guard state.link === link else {
                lock.unlock()
                return
            }
            let chunk = state.fromGuest
            state.fromGuest = Data()
            let wake = self.wake
            lock.unlock()
            // OUT transfers the full buffer turned away can go on.
            wake?()
            guard Self.write(chunk, to: link.socket) else { break }
        }
        let wake: (@Sendable () -> Void)? = lock.withLock {
            guard state.link === link else { return nil }
            end(notifying: true)
            return self.wake
        }
        wake?()
    }

    private static func write(_ data: Data, to socket: Int32) -> Bool {
        data.withUnsafeBytes { bytes in
            guard let start = bytes.baseAddress else { return true }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(socket, start + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { return false }
                offset += count
            }
            return true
        }
    }

    // Ends the connection: the pumps stop, what either end had not read goes, and the carrier drops.
    private func end(notifying: Bool) {
        guard let link = state.link else { return }
        state.link = nil
        shutdown(link.socket, SHUT_RDWR)
        state.toGuest = ByteQueue()
        state.fromGuest = Data()
        if notifying {
            Self.notify(&state.notifications, connected: false)
        }
        lock.broadcast()
    }

    // MARK: - Saved state (ADR-0064)

    // The line as the guest set it. The connection is the host process's and ends with the run.
    struct SavedState: Codable, Equatable, Sendable {
        var standard: USBStandardRequests.SavedState
        var lineCoding: Data
        var terminalReady: Bool
        var waiting: Bool
        var isConnected: Bool
        var notifications: [Data]
    }

    func capture() -> DeviceState {
        lock.withLock {
            .serialPort(
                SavedState(
                    standard: state.standard.saved, lineCoding: state.lineCoding, terminalReady: state.terminalReady,
                    waiting: state.waiting, isConnected: state.link != nil, notifications: state.notifications))
        }
    }

    // Without a connection. A program the saved one served is told that DCD and DSR dropped, and lowers DTR and
    // raises it again for the next, as ADR-0028 has it.
    func restore(_ saved: DeviceState) throws {
        guard case .serialPort(let saved) = saved else { throw DeviceState.mismatch("the USB serial port", saved) }
        guard saved.lineCoding.count == 7, saved.notifications.count <= Self.notificationLimit,
            saved.notifications.allSatisfy({ $0.count == 10 })
        else { throw DeviceState.invalid("the USB serial port", "has a line coding or notifications of another size") }
        try lock.withLock {
            end(notifying: false)
            var restored = State()
            try restored.standard.restore(
                saved.standard, endpoints: [Self.bulkIn, Self.bulkOut, Self.notification], device: "the USB serial port"
            )
            restored.lineCoding = saved.lineCoding
            restored.terminalReady = saved.terminalReady
            restored.waiting = saved.waiting && !saved.isConnected
            restored.notifications = saved.notifications
            if saved.isConnected {
                Self.notify(&restored.notifications, connected: false)
            }
            state = restored
        }
    }

    // Notifications the guest has not taken: a connection's start and end each give one. Each says the whole state,
    // so past the limit the oldest go.
    private static let notificationLimit = 64

    private static func notify(_ notifications: inout [Data], connected: Bool) {
        notifications.append(serialState(connected: connected))
        notifications.removeFirst(max(0, notifications.count - notificationLimit))
    }

    // SerialState (6.5.4): DCD and DSR while a host process is connected.
    private static func serialState(connected: Bool) -> Data {
        Data([0xA1, 0x20, 0, 0] + USBDescriptor.le(communicationsInterface) + [2, 0, connected ? 0b11 : 0, 0])
    }

    // MARK: - Endpoints

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        lock.withLock {
            guard state.standard.configuration != 0 else { return .pending }
            switch UInt8(endpoint) | 0x80 {
            case Self.notification:
                guard !state.standard.halted.contains(Self.notification) else { return .stalled }
                return state.notifications.isEmpty ? .pending : .completed(state.notifications.removeFirst())
            case Self.bulkIn:
                guard !state.standard.halted.contains(Self.bulkIn) else { return .stalled }
                guard !state.toGuest.isEmpty else { return .pending }
                let part = state.toGuest.take(upTo: length)
                lock.broadcast()
                return .completed(part)
            default:
                return .pending
            }
        }
    }

    // Without a connection, what the guest sends goes nowhere, as on a line without a carrier.
    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        lock.withLock {
            guard endpoint == Int(Self.bulkOut), state.standard.configuration != 0 else { return .pending }
            guard !state.standard.halted.contains(Self.bulkOut) else { return .stalled }
            guard state.link != nil else { return .completed(Data()) }
            guard state.fromGuest.count < Self.bufferLimit else { return .pending }
            state.fromGuest.append(data)
            lock.broadcast()
            return .completed(Data())
        }
    }

    // MARK: - Control endpoint

    func control(_ setup: USBSetup, data: Data) -> Data? {
        lock.withLock {
            let reply = handle(setup, data: data)
            return reply.map { setup.isIn ? Data($0.prefix(Int(setup.length))) : Data() }
        }
    }

    private func handle(_ setup: USBSetup, data: Data) -> Data? {
        switch state.standard.handle(setup, endpoints: [Self.bulkIn, Self.bulkOut, Self.notification]) {
        case .data(let reply):
            // A new configuration starts the port over, as a program must open it again.
            if (setup.requestType, setup.request) == (0x00, 0x09) {
                end(notifying: false)
                state.terminalReady = false
                state.waiting = false
                state.notifications = []
            }
            return reply
        case .stall: return nil
        case .unhandled: break
        }
        switch (setup.requestType, setup.request) {
        case (0x80, 0x06):
            return descriptor(type: UInt8(setup.value >> 8), index: UInt8(setup.value & 0xFF))
        default:
            break
        }
        guard setup.index == Self.communicationsInterface else { return nil }
        switch (setup.requestType, setup.request) {
        // The port speaks no control protocol: commands go nowhere, and there is never a response (CDC 6.2.1).
        case (0x21, 0x00):
            return Data()
        case (0xA1, 0x01):
            return Data()
        case (0x21, 0x20):
            guard data.count == 7 else { return nil }
            state.lineCoding = data
            return Data()
        case (0xA1, 0x21):
            return state.lineCoding
        // DTR rising means a program waits for a connection; falling, that it has let the last one go.
        case (0x21, 0x22) where setup.length == 0:
            let ready = setup.value & 1 != 0
            if ready, !state.terminalReady {
                state.waiting = true
            } else if !ready {
                state.waiting = false
                end(notifying: true)
            }
            state.terminalReady = ready
            return Data()
        default:
            return nil
        }
    }

    // MARK: - Descriptors

    private func descriptor(type: UInt8, index: UInt8) -> Data? {
        switch type {
        case 1: return Data(deviceDescriptor)
        case 2 where index == 0: return Data(configurationDescriptor(type: 2, packetSize: 512))
        case 3:
            return USBDescriptor.string(
                index, of: [USBDescriptor.manufacturer, DeviceIdentifiers.serialPortProduct, serial])
        case 6: return Data([10, 6] + USBDescriptor.le(0x0200) + [0xEF, 0x02, 0x01, 64, 1, 0])
        case 7 where index == 0: return Data(configurationDescriptor(type: 7, packetSize: 64))
        default: return nil
        }
    }

    // A high-speed device whose two interfaces an association descriptor makes one function.
    private var deviceDescriptor: [UInt8] {
        [18, 1] + USBDescriptor.le(0x0200) + [0xEF, 0x02, 0x01, 64] + USBDescriptor.le(id.vendor)
            + USBDescriptor.le(id.product) + USBDescriptor.le(0x0100) + [1, 2, 3, 1]
    }

    // The communications interface with its functional descriptors and notification endpoint, then the data
    // interface with the bulk pair (CDC 5.2, 5.3; PSTN 5.3).
    private func configurationDescriptor(type: UInt8, packetSize: UInt16) -> [UInt8] {
        // The function and its communications interface are named with the product string, index 2, which Windows
        // reports for the function the agent opens whichever of the three strings it takes (ADR-0057).
        let association: [UInt8] = [8, 0x0B, 0, 2, 0x02, 0x02, 0x00, 2]
        let communications: [UInt8] = [9, 4, 0, 0, 1, 0x02, 0x02, 0x00, 2]
        let header: [UInt8] = [5, 0x24, 0x00] + USBDescriptor.le(0x0120)
        // No call management, which is for modems.
        let callManagement: [UInt8] = [5, 0x24, 0x01, 0x00, 1]
        // SetLineCoding, GetLineCoding, SetControlLineState and SerialState.
        let abstractControl: [UInt8] = [4, 0x24, 0x02, 0x02]
        let union: [UInt8] = [5, 0x24, 0x06, 0, 1]
        // 16-byte notifications, polled every 32 ms at either speed.
        let notification: [UInt8] = [7, 5, Self.notification, 3] + USBDescriptor.le(16) + [type == 2 ? 9 : 32]
        let data: [UInt8] = [9, 4, 1, 0, 2, 0x0A, 0x00, 0x00, 0]
        let endpoints =
            [7, 5, Self.bulkIn, 2] + USBDescriptor.le(packetSize) + [0] + [7, 5, Self.bulkOut, 2]
            + USBDescriptor.le(packetSize) + [0]
        let function =
            association + communications + header + callManagement + abstractControl + union + notification + data
            + endpoints
        return [9, type] + USBDescriptor.le(UInt16(9 + function.count)) + [2, 1, 0, 0x80, 50] + function
    }

    private static func le(_ value: UInt32) -> [UInt8] {
        withUnsafeBytes(of: value.littleEndian) { Array($0) }
    }
}
