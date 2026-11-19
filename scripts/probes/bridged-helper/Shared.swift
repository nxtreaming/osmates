// Evidence for ADR-0209, not product code.
import Darwin
import Dispatch
import Foundation
import vmnet

enum Names {
    static let probe = "com.osmates.probe.bridged"
    static let helper = "com.osmates.probe.bridged.helper"
    static let daemonPlist = "com.osmates.probe.bridged.helper.plist"
}

enum Key {
    static let operation = "op"
    static let interface = "interface"
    static let mac = "mac"
    static let refused = "refused"
    static let report = "report"
    static let socket = "socket"
    static let mtu = "mtu"
    static let maximumPacket = "maxPacket"
    static let toNetwork = "toNetwork"
    static let toGuest = "toGuest"
    static let lostToGuest = "lostToGuest"
    static let droppedSource = "droppedSource"
    static let droppedSize = "droppedSize"
    static let notForGuest = "notForGuest"
}

let stampFormat: DateFormatter = {
    let format = DateFormatter()
    format.dateFormat = "HH:mm:ss.SSS"
    return format
}()
let sayLock = NSLock()

func say(_ text: String) {
    sayLock.withLock { print("[\(stampFormat.string(from: Date()))] \(text)") }
}

func milliseconds(since start: Date) -> String {
    String(format: "%.0f ms", Date().timeIntervalSince(start) * 1000)
}

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Value?

    var value: Value? {
        get { lock.withLock { stored } }
        set { lock.withLock { stored = newValue } }
    }
}

// MARK: requests

enum Refusal: String, Error, CaseIterable {
    case unknownOperation
    case unexpectedKey
    case notAString
    case interfaceName
    case interfaceNotBridgeable
    case macFormat
    case macMulticast
    case macNotLocallyAdministered
    case macInUse
    case alreadyOpen
    case tooManySessions
    case vmnet
}

struct OpenRequest: Equatable {
    let interface: String
    let mac: [UInt8]
}

enum Request: Equatable {
    case open(OpenRequest)
    case stats
}

func parseRequest(_ fields: [String: String]) -> Result<Request, Refusal> {
    switch fields[Key.operation] {
    case "stats":
        guard fields.count == 1 else { return .failure(.unexpectedKey) }
        return .success(.stats)
    case "open":
        guard Set(fields.keys).isSubset(of: [Key.operation, Key.interface, Key.mac]) else {
            return .failure(.unexpectedKey)
        }
        guard let name = fields[Key.interface], isInterfaceName(name) else { return .failure(.interfaceName) }
        guard let text = fields[Key.mac], let mac = parseMAC(text) else { return .failure(.macFormat) }
        if mac[0] & 1 != 0 { return .failure(.macMulticast) }
        if mac[0] & 2 == 0 { return .failure(.macNotLocallyAdministered) }
        return .success(.open(OpenRequest(interface: name, mac: mac)))
    default:
        return .failure(.unknownOperation)
    }
}

// IFNAMSIZ is 16 with the NUL.
func isInterfaceName(_ name: String) -> Bool {
    let bytes = Array(name.utf8)
    return (1...15).contains(bytes.count)
        && bytes.allSatisfy { (0x30...0x39).contains($0) || (0x41...0x5a).contains($0) || (0x61...0x7a).contains($0) }
}

func parseMAC(_ text: String) -> [UInt8]? {
    let parts = text.split(separator: ":", omittingEmptySubsequences: false)
    guard text.utf8.count == 17, parts.count == 6 else { return nil }
    var bytes: [UInt8] = []
    let hex = Set("0123456789abcdefABCDEF".utf8)
    for part in parts {
        // UInt8(_:radix:) alone takes "+1".
        guard part.utf8.count == 2, part.utf8.allSatisfy(hex.contains), let value = UInt8(part, radix: 16) else {
            return nil
        }
        bytes.append(value)
    }
    return bytes
}

func macText(_ mac: [UInt8]) -> String { mac.map { String(format: "%02x", $0) }.joined(separator: ":") }

// MARK: frames

enum Outgoing: Equatable {
    case pass
    case size
    case source
}

func checkOutgoing(_ frame: UnsafeRawBufferPointer, mac: [UInt8], maximum: Int) -> Outgoing {
    guard frame.count >= 14, frame.count <= maximum else { return .size }
    for index in 0..<6 where frame[6 + index] != mac[index] { return .source }
    return .pass
}

func isForGuest(_ frame: UnsafeRawBufferPointer, mac: [UInt8]) -> Bool {
    guard frame.count >= 14 else { return false }
    if frame[0] & 1 != 0 { return true }
    for index in 0..<6 where frame[index] != mac[index] { return false }
    return true
}

// RFC 6691 and RFC 1624: the file handle's MTU is 1500 at least, and a Mac's link can be less.
func clampMSS(_ frame: UnsafeMutableRawBufferPointer, maximumPacket: Int) -> Bool {
    guard frame.count >= 14 else { return false }
    let tcp: Int
    let limit: Int
    switch Int(frame[12]) << 8 | Int(frame[13]) {
    case 0x0800:
        guard frame.count >= 34, frame[14] >> 4 == 4, frame[23] == 6 else { return false }
        let headerLength = Int(frame[14] & 0xf) * 4
        guard headerLength >= 20, (Int(frame[20]) << 8 | Int(frame[21])) & 0x3fff == 0 else { return false }
        tcp = 14 + headerLength
        limit = maximumPacket - 14 - 40
    case 0x86dd:
        guard frame.count >= 54, frame[20] == 6 else { return false }
        tcp = 54
        limit = maximumPacket - 14 - 60
    default:
        return false
    }
    guard frame.count >= tcp + 20, frame[tcp + 13] & 0x02 != 0 else { return false }
    let end = tcp + Int(frame[tcp + 12] >> 4) * 4
    guard end > tcp + 20, frame.count >= end else { return false }
    var index = tcp + 20
    while index + 1 < end {
        switch frame[index] {
        case 0:
            return false
        case 1:
            index += 1
            continue
        default:
            break
        }
        let length = Int(frame[index + 1])
        guard length >= 2, index + length <= end else { return false }
        // The checksum's words start at the TCP header; an MSS at an odd offset is left as it came.
        guard frame[index] == 2, length == 4, (index + 2 - tcp) % 2 == 0 else {
            index += length
            continue
        }
        let old = Int(frame[index + 2]) << 8 | Int(frame[index + 3])
        guard old > limit, limit > 0 else { return false }
        frame[index + 2] = UInt8(limit >> 8)
        frame[index + 3] = UInt8(limit & 0xff)
        let checksum = tcp + 16
        var sum = UInt32(~(UInt16(frame[checksum]) << 8 | UInt16(frame[checksum + 1])))
        sum += UInt32(~UInt16(old)) + UInt32(limit)
        while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
        let updated = ~UInt16(sum)
        frame[checksum] = UInt8(updated >> 8)
        frame[checksum + 1] = UInt8(updated & 0xff)
        return true
    }
    return false
}

// MARK: sockets

// SO_RCVBUF four times SO_SNDBUF, as VZFileHandleNetworkDeviceAttachment's documentation asks.
func setFrameBuffers(_ descriptor: Int32) {
    var send = Int32(1 << 20)
    var receive = Int32(4 << 20)
    var on = Int32(1)
    let size = socklen_t(MemoryLayout<Int32>.size)
    setsockopt(descriptor, SOL_SOCKET, SO_SNDBUF, &send, size)
    setsockopt(descriptor, SOL_SOCKET, SO_RCVBUF, &receive, size)
    setsockopt(descriptor, SOL_SOCKET, SO_NOSIGPIPE, &on, size)
}

func frameSocketPair() -> (Int32, Int32)? {
    var descriptors: [Int32] = [-1, -1]
    guard socketpair(AF_UNIX, SOCK_DGRAM, 0, &descriptors) == 0 else { return nil }
    descriptors.forEach(setFrameBuffers)
    return (descriptors[0], descriptors[1])
}

// MARK: vmnet

func statusName(_ status: vmnet_return_t) -> String {
    switch status.rawValue {
    case 1000: "VMNET_SUCCESS"
    case 1001: "VMNET_FAILURE"
    case 1002: "VMNET_MEM_FAILURE"
    case 1003: "VMNET_INVALID_ARGUMENT"
    case 1004: "VMNET_SETUP_INCOMPLETE"
    case 1005: "VMNET_INVALID_ACCESS"
    case 1006: "VMNET_PACKET_TOO_BIG"
    case 1007: "VMNET_BUFFER_EXHAUSTED"
    case 1008: "VMNET_TOO_MANY_PACKETS"
    case 1009: "VMNET_SHARING_SERVICE_BUSY"
    case 1010: "VMNET_NOT_AUTHORIZED"
    default: "status \(status.rawValue)"
    }
}

func describe(_ object: xpc_object_t) -> String {
    let pointer = xpc_copy_description(object)
    defer { free(pointer) }
    return String(cString: pointer)
}

final class VmnetPort: @unchecked Sendable {
    let reference: interface_ref
    let queue: DispatchQueue
    let mtu: Int
    let maximumPacket: Int
    let readLimit: Int
    let writeLimit: Int
    let parameters: String
    let assignedMAC: [UInt8]?
    private let lock = NSLock()
    private var stopped = false

    private init(reference: interface_ref, queue: DispatchQueue, parameters: xpc_object_t) {
        self.reference = reference
        self.queue = queue
        mtu = Int(xpc_dictionary_get_uint64(parameters, vmnet_mtu_key))
        maximumPacket = Int(xpc_dictionary_get_uint64(parameters, vmnet_max_packet_size_key))
        let read = Int(xpc_dictionary_get_uint64(parameters, vmnet_read_max_packets_key))
        let write = Int(xpc_dictionary_get_uint64(parameters, vmnet_write_max_packets_key))
        readLimit = max(read, 1)
        writeLimit = max(write, 1)
        self.parameters = describe(parameters)
        assignedMAC = xpc_dictionary_get_string(parameters, vmnet_mac_address_key).flatMap {
            parseMAC(String(cString: $0))
        }
    }

    static func start(
        _ label: String, limit: Double,
        _ call: (DispatchQueue, @escaping (vmnet_return_t, xpc_object_t?) -> Void) -> interface_ref?
    ) -> (port: VmnetPort?, report: String) {
        let queue = DispatchQueue(label: "com.osmates.probe.bridged.\(label)", qos: .userInitiated)
        let done = DispatchSemaphore(value: 0)
        let answer = Box<(vmnet_return_t, xpc_object_t?)>()
        let started = Date()
        let reference = call(queue) { status, parameters in
            answer.value = (status, parameters)
            done.signal()
        }
        let wait = reference == nil ? 2 : limit
        guard done.wait(timeout: .now() + wait) == .success, let (status, parameters) = answer.value else {
            return (
                nil, reference == nil ? "no interface, and no status within 2 s" : "no answer within \(Int(limit)) s"
            )
        }
        let elapsed = milliseconds(since: started)
        guard let reference, status == .VMNET_SUCCESS, let parameters else {
            return (nil, "\(statusName(status)) after \(elapsed)\(reference == nil ? ", no interface" : "")")
        }
        let port = VmnetPort(reference: reference, queue: queue, parameters: parameters)
        return (
            port,
            "VMNET_SUCCESS after \(elapsed): mtu \(port.mtu), max packet \(port.maximumPacket), "
                + "read \(port.readLimit), write \(port.writeLimit), parameters \(port.parameters)"
        )
    }

    func onReadable(_ handler: (() -> Void)?) {
        guard let handler else {
            vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, nil, nil)
            return
        }
        vmnet_interface_set_event_callback(reference, .VMNET_INTERFACE_PACKETS_AVAILABLE, queue) { _, _ in handler() }
    }

    func read(_ buffers: [UnsafeMutableRawBufferPointer]) -> [Int] {
        Self.withPackets(Array(buffers.prefix(readLimit))) { packets, count in
            guard vmnet_read(reference, packets, &count) == .VMNET_SUCCESS else { return [] }
            return (0..<Int(count)).map { packets[$0].vm_pkt_size }
        }
    }

    func write(_ frames: [UnsafeRawBufferPointer]) {
        var remaining = frames[...]
        while !remaining.isEmpty {
            let batch = remaining.prefix(writeLimit)
            remaining = remaining.dropFirst(batch.count)
            Self.withPackets(batch.map { UnsafeMutableRawBufferPointer(mutating: $0) }) { packets, count in
                _ = vmnet_write(reference, packets, &count)
            }
        }
    }

    func stop(limit: Double = 5) -> String {
        let first = lock.withLock {
            defer { stopped = true }
            return !stopped
        }
        guard first else { return "already stopped" }
        onReadable(nil)
        let done = DispatchSemaphore(value: 0)
        let answer = Box<vmnet_return_t>()
        let started = Date()
        let status = vmnet_stop_interface(reference, queue) { status in
            answer.value = status
            done.signal()
        }
        guard status == .VMNET_SUCCESS else { return "\(statusName(status)) at once" }
        guard done.wait(timeout: .now() + limit) == .success, let stopped = answer.value else {
            return "no answer within \(Int(limit)) s"
        }
        return "\(statusName(stopped)) after \(milliseconds(since: started))"
    }

    private static func withPackets<Result>(
        _ buffers: [UnsafeMutableRawBufferPointer], _ body: (UnsafeMutablePointer<vmpktdesc>, inout Int32) -> Result
    ) -> Result {
        let vectors = UnsafeMutablePointer<iovec>.allocate(capacity: max(buffers.count, 1))
        let packets = UnsafeMutablePointer<vmpktdesc>.allocate(capacity: max(buffers.count, 1))
        defer {
            vectors.deallocate()
            packets.deallocate()
        }
        for (index, buffer) in buffers.enumerated() {
            vectors[index] = iovec(iov_base: buffer.baseAddress, iov_len: buffer.count)
            packets[index] = vmpktdesc(
                vm_pkt_size: buffer.count, vm_pkt_iov: vectors + index, vm_pkt_iovcnt: 1, vm_flags: 0)
        }
        var count = Int32(buffers.count)
        return body(packets, &count)
    }
}

// A frame the socket cannot take within 10 ms is lost, as on a wire.
func sendFrame(_ socket: Int32, _ frame: UnsafeRawBufferPointer, stopping: () -> Bool) -> Bool {
    for _ in 0...100 {
        if send(socket, frame.baseAddress, frame.count, 0) >= 0 { return true }
        guard errno == ENOBUFS || errno == EAGAIN || errno == EINTR, !stopping() else { return false }
        usleep(100)
    }
    return false
}

// shutdown(2) cannot wake a recv once the peer has closed (ENOTCONN), so receives time out every 250 ms.
func wakeReceives(_ socket: Int32) {
    var wait = timeval(tv_sec: 0, tv_usec: 250_000)
    setsockopt(socket, SOL_SOCKET, SO_RCVTIMEO, &wait, socklen_t(MemoryLayout<timeval>.size))
}

final class FramePump: @unchecked Sendable {
    struct Counts {
        var toNetwork = 0
        var toGuest = 0
        var lostToGuest = 0
    }

    private let socket: Int32
    private let port: VmnetPort
    private let toNetwork: (UnsafeMutableRawBufferPointer) -> Bool
    private let toGuest: (UnsafeMutableRawBufferPointer) -> Bool
    private let lock = NSLock()
    private var stopping = false
    private var counted = Counts()
    private let wake = DispatchSemaphore(value: 0)
    private let ended = DispatchGroup()

    init(
        socket: Int32, port: VmnetPort, toNetwork: @escaping (UnsafeMutableRawBufferPointer) -> Bool,
        toGuest: @escaping (UnsafeMutableRawBufferPointer) -> Bool
    ) {
        self.socket = socket
        self.port = port
        self.toNetwork = toNetwork
        self.toGuest = toGuest
        wakeReceives(socket)
    }

    var counts: Counts { lock.withLock { counted } }

    private var isStopping: Bool { lock.withLock { stopping } }

    func start() {
        ended.enter()
        Thread.detachNewThread { [self] in
            Thread.current.qualityOfService = .userInitiated
            fromSocket()
            ended.leave()
        }
        ended.enter()
        Thread.detachNewThread { [self] in
            Thread.current.qualityOfService = .userInitiated
            fromNetwork()
            ended.leave()
        }
        port.onReadable { [wake] in wake.signal() }
    }

    // The caller closes the socket and stops the interface afterwards.
    func stop() {
        let first = lock.withLock {
            defer { stopping = true }
            return !stopping
        }
        guard first else { return }
        port.onReadable(nil)
        shutdown(socket, SHUT_RDWR)
        wake.signal()
        ended.wait()
    }

    private func fromSocket() {
        let size = 65536
        let batch = min(max(port.writeLimit, 1), 64)
        let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: size * batch, alignment: 16)
        defer { storage.deallocate() }
        var frames: [UnsafeRawBufferPointer] = []
        while !isStopping {
            frames.removeAll(keepingCapacity: true)
            for index in 0..<batch {
                let buffer = UnsafeMutableRawBufferPointer(rebasing: storage[(index * size)..<((index + 1) * size)])
                let received = recv(socket, buffer.baseAddress, size, index == 0 ? 0 : MSG_DONTWAIT)
                if received > 0 {
                    let frame = UnsafeMutableRawBufferPointer(rebasing: buffer[0..<received])
                    if toNetwork(frame) { frames.append(UnsafeRawBufferPointer(frame)) }
                    continue
                }
                if received < 0, errno != EAGAIN, errno != EWOULDBLOCK, errno != EINTR {
                    if !frames.isEmpty { port.write(frames) }
                    return
                }
                break
            }
            if !frames.isEmpty {
                port.write(frames)
                lock.withLock { counted.toNetwork += frames.count }
            }
        }
    }

    private func fromNetwork() {
        let size = max(port.maximumPacket, 1514)
        let count = max(port.readLimit, 1)
        let storage = UnsafeMutableRawBufferPointer.allocate(byteCount: size * count, alignment: 16)
        defer { storage.deallocate() }
        let buffers = (0..<count).map {
            UnsafeMutableRawBufferPointer(rebasing: storage[($0 * size)..<(($0 + 1) * size)])
        }
        while !isStopping {
            let lengths = port.read(buffers)
            guard !lengths.isEmpty else {
                wake.wait()
                continue
            }
            for (index, length) in lengths.enumerated() where length > 0 {
                let frame = UnsafeMutableRawBufferPointer(rebasing: buffers[index][0..<length])
                guard toGuest(frame) else { continue }
                let sent = sendFrame(socket, UnsafeRawBufferPointer(frame)) { isStopping }
                lock.withLock {
                    if sent { counted.toGuest += 1 } else { counted.lostToGuest += 1 }
                }
            }
        }
    }
}

// MARK: bridged

func bridgeableInterfaces() -> [String] {
    guard let list = vmnet_copy_shared_interface_list() else { return [] }
    return (0..<xpc_array_get_count(list)).compactMap { index in
        xpc_array_get_string(list, index).map { String(cString: $0) }
    }
}

// No MAC key: vmnet learns the MAC from the frames, as for the engine's interfaces.
func startBridged(
    _ name: String, allocate: Bool = false, offloads: Bool = false, mode: operating_modes_t = .VMNET_BRIDGED_MODE
) -> (port: VmnetPort?, report: String) {
    VmnetPort.start("bridged-\(name)", limit: 8) { queue, handler in
        let description = xpc_dictionary_create(nil, nil, 0)
        xpc_dictionary_set_uint64(description, vmnet_operation_mode_key, UInt64(mode.rawValue))
        if mode == .VMNET_BRIDGED_MODE {
            xpc_dictionary_set_string(description, vmnet_shared_interface_name_key, name)
        }
        xpc_dictionary_set_bool(description, vmnet_allocate_mac_address_key, allocate)
        if offloads {
            xpc_dictionary_set_bool(description, vmnet_enable_checksum_offload_key, true)
            xpc_dictionary_set_bool(description, vmnet_enable_tso_key, true)
        }
        return vmnet_start_interface(description, queue, handler)
    }
}

func tryBridged(_ name: String, options: ArraySlice<String>) {
    let modes: [String: operating_modes_t] = [
        "bridged": .VMNET_BRIDGED_MODE, "host": .VMNET_HOST_MODE, "shared": .VMNET_SHARED_MODE,
    ]
    var modeName = "bridged"
    if let flag = options.firstIndex(of: "--mode"), options.index(after: flag) < options.endIndex {
        modeName = options[options.index(after: flag)]
    }
    guard let mode = modes[modeName] else {
        say("unknown mode \(modeName)")
        exit(2)
    }
    let allocate = options.contains("--allocate")
    let offloads = options.contains("--offloads")
    say("uid \(getuid()), euid \(geteuid()); macOS \(ProcessInfo.processInfo.operatingSystemVersionString)")
    say("bridgeable: \(bridgeableInterfaces().joined(separator: " "))")
    // vmnet started en5, which its list leaves out, and never answered for bridge0 (27.0.1).
    if mode == .VMNET_BRIDGED_MODE, !bridgeableInterfaces().contains(name), !options.contains("--unlisted") {
        say("\(name) is not in vmnet's list; --unlisted tries it anyway")
        exit(2)
    }
    let (port, report) = startBridged(name, allocate: allocate, offloads: offloads, mode: mode)
    let target = mode == .VMNET_BRIDGED_MODE ? " on \(name)" : ""
    say("start \(modeName)\(target), allocate \(allocate), offloads \(offloads): \(report)")
    guard let port else { return }
    say("stop: \(port.stop())")
}

final class Dropped: @unchecked Sendable {
    private let lock = NSLock()
    private var counts = (source: 0, size: 0, notForGuest: 0, clamped: 0)

    var text: String {
        lock.withLock {
            "droppedSource \(counts.source), droppedSize \(counts.size), notForGuest \(counts.notForGuest), "
                + "clamped \(counts.clamped)"
        }
    }

    var values: (source: Int, size: Int, notForGuest: Int, clamped: Int) { lock.withLock { counts } }

    func add(_ change: (inout (source: Int, size: Int, notForGuest: Int, clamped: Int)) -> Void) {
        lock.withLock { change(&counts) }
    }
}

// The helper passes clamp false: root reads no further than a frame's MAC addresses.
func bridgedPump(socket: Int32, port: VmnetPort, mac: [UInt8], dropped: Dropped, clamp: Bool) -> FramePump {
    let maximum = port.maximumPacket
    return FramePump(
        socket: socket, port: port,
        toNetwork: { frame in
            switch checkOutgoing(UnsafeRawBufferPointer(frame), mac: mac, maximum: maximum) {
            case .pass:
                if clamp, clampMSS(frame, maximumPacket: maximum) { dropped.add { $0.clamped += 1 } }
                return true
            case .size:
                dropped.add { $0.size += 1 }
            case .source:
                dropped.add { $0.source += 1 }
            }
            return false
        },
        toGuest: { frame in
            guard isForGuest(UnsafeRawBufferPointer(frame), mac: mac) else {
                dropped.add { $0.notForGuest += 1 }
                return false
            }
            if clamp, clampMSS(frame, maximumPacket: maximum) { dropped.add { $0.clamped += 1 } }
            return true
        })
}
