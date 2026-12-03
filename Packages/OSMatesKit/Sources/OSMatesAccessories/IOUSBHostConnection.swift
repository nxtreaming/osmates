import AccessoryAccess
import Foundation
import IOKit
import IOKit.usb
import IOUSBHost
import OSMatesApplication
import OSMatesDomain
import os

// A device the person gave OSMates, opened for this worker through AccessoryAccess, on IOUSBHost's documented device,
// interface and pipe APIs (ADR-0192). Every completion of IOUSBHost's runs on `queue`, the service queue the accessory
// was opened with, or on the queue of an interface.
@available(macOS 27.0, *)
final class IOUSBHostConnection: USBHostConnection, @unchecked Sendable {
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "usb")
    // IOUSBHostDefaultControlCompletionTimeout, which is a macro.
    private static let controlTimeout: TimeInterval = 5

    let speed: USBConnectionSpeed
    let deviceDescriptor: Data
    private let accessory: AAUSBAccessory
    private let device: IOUSBHostDevice
    private let queue: DispatchQueue
    private struct State {
        var interfaces: [IOUSBHostInterface] = []
        var removed: (@Sendable () -> Void)?
        var notificationPort: IONotificationPortRef?
        var notification: io_object_t = IO_OBJECT_NULL
        var isClosed = false
    }

    // Guards `state`.
    private let lock = NSLock()
    private var state = State()

    init(accessory: AAUSBAccessory, device: IOUSBHostDevice, queue: DispatchQueue) {
        self.accessory = accessory
        self.device = device
        self.queue = queue
        deviceDescriptor = accessory.deviceDescriptorData
        speed = Self.speed(
            of: accessory.registryID, descriptor: accessory.deviceDescriptorData,
            configuration: accessory.configurationDescriptorData)
    }

    func configurationDescriptor(at index: UInt8) -> Data? {
        guard let descriptor = try? device.configurationDescriptor(with: Int(index)) else { return nil }
        return Data(bytes: descriptor, count: Int(UInt16(littleEndian: descriptor.pointee.wTotalLength)))
    }

    func request(
        _ request: USBDeviceRequest, data: Data,
        completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void
    ) {
        let buffer = IOBuffer(
            request.isIn
                ? (request.length == 0 ? nil : NSMutableData(length: Int(request.length)))
                : (data.isEmpty ? nil : NSMutableData(data: data.prefix(Int(request.length)))))
        // An OUT data stage the guest wrote shorter than its wLength is sent as it is.
        let setup = IOUSBDeviceRequest(
            bmRequestType: request.requestType, bRequest: request.request, wValue: request.value,
            wIndex: request.index,
            wLength: request.isIn ? request.length : UInt16(min(Int(request.length), data.count)))
        let isIn = request.isIn
        do {
            try device.__enqueue(setup, data: buffer.data, completionTimeout: Self.controlTimeout) {
                status, transferred in
                completion(Self.result(status, isIn ? buffer : nil, transferred))
            }
        } catch {
            let failure = Self.failure(error)
            queue.async { completion(.failure(failure)) }
        }
    }

    func configure(_ value: UInt8) throws(USBHostFailure) {
        do {
            try device.__configure(withValue: Int(value), matchInterfaces: false)
        } catch {
            throw Self.failure(error)
        }
    }

    // Interfaces are the device's children in the service plane. They are found there rather than by matching,
    // since their configuration registers none for matching: no driver of the Mac's takes them.
    func openInterface(_ number: UInt8) throws(USBHostFailure) -> any USBHostInterface {
        guard let service = child(interface: number) else { throw .notReady }
        defer { IOObjectRelease(service) }
        let interface: IOUSBHostInterface
        do {
            interface = try IOUSBHostInterface(__ioService: service, options: [], queue: queue, interestHandler: nil)
        } catch {
            throw Self.failure(error)
        }
        let closed = lock.withLock {
            if !state.isClosed { state.interfaces.append(interface) }
            return state.isClosed
        }
        if closed {
            interface.destroy()
            throw .gone
        }
        return HostInterface(interface: interface, queue: queue)
    }

    private func child(interface number: UInt8) -> io_service_t? {
        var iterator: io_iterator_t = IO_OBJECT_NULL
        guard IORegistryEntryGetChildIterator(device.ioService, kIOServicePlane, &iterator) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iterator) }
        while case let child = IOIteratorNext(iterator), child != IO_OBJECT_NULL {
            let value =
                IORegistryEntryCreateCFProperty(
                    child, kUSBHostMatchingPropertyInterfaceNumber as CFString, kCFAllocatorDefault, 0)?
                .takeRetainedValue() as? NSNumber
            if IOObjectConformsTo(child, "IOUSBHostInterface") != 0, value?.intValue == Int(number) {
                return child
            }
            IOObjectRelease(child)
        }
        return nil
    }

    func onRemoval(_ removed: @escaping @Sendable () -> Void) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return }
        IONotificationPortSetDispatchQueue(port, queue)
        var notification: io_object_t = IO_OBJECT_NULL
        let context = Unmanaged.passUnretained(self).toOpaque()
        let result = IOServiceAddInterestNotification(
            port, device.ioService, kIOGeneralInterest,
            { context, _, message, _ in
                guard let context, message == IOUSBHostConnection.serviceIsTerminated else { return }
                Unmanaged<IOUSBHostConnection>.fromOpaque(context).takeUnretainedValue().wasRemoved()
            }, context, &notification)
        guard result == KERN_SUCCESS else {
            IONotificationPortDestroy(port)
            Self.logger.error("USB device: its removal cannot be followed, \(result)")
            return
        }
        lock.withLock {
            state.removed = removed
            state.notificationPort = port
            state.notification = notification
        }
    }

    // The frame the Mac's controller is in now, which isochronous transfers name (ADR-0208); zero is no answer.
    func currentFrame() -> UInt64? {
        let frame = device.__frameNumber(withTime: nil)
        return frame == 0 ? nil : frame
    }

    // kIOMessageServiceIsTerminated, iokit_common_msg(0x010), which is a macro.
    private static let serviceIsTerminated: natural_t = 0xE000_0010

    private func wasRemoved() {
        let removed = lock.withLock {
            defer { state.removed = nil }
            return state.removed
        }
        removed?()
    }

    deinit {
        let (port, notification) = lock.withLock { (state.notificationPort, state.notification) }
        if notification != IO_OBJECT_NULL {
            IOObjectRelease(notification)
        }
        if let port {
            IONotificationPortDestroy(port)
        }
    }

    // Interfaces first, then the accessory, which invalidates every IOUSBHostDevice of it. The device goes back to
    // macOS's drivers.
    func close() {
        let (interfaces, port, notification) = lock.withLock {
            defer {
                state.interfaces = []
                state.removed = nil
                state.notificationPort = nil
                state.notification = IO_OBJECT_NULL
                state.isClosed = true
            }
            return (state.isClosed ? [] : state.interfaces, state.notificationPort, state.notification)
        }
        if notification != IO_OBJECT_NULL {
            IOObjectRelease(notification)
        }
        if let port {
            IONotificationPortDestroy(port)
        }
        for interface in interfaces {
            interface.destroy()
        }
        let registryID = accessory.registryID
        accessory.close { error in
            if let error {
                Self.logger.error(
                    "USB device \(registryID): macOS did not take it back, \(error.localizedDescription, privacy: .public)"
                )
            }
        }
    }

    // MARK: - Speed and errors

    // IOUSBHostDevice's matching dictionary names a speed, which IOKit matches against the device's connection: the
    // speeds of tIOUSBHostConnectionSpeed. Without a match, the descriptors'.
    static func speed(of registryID: UInt64, descriptor: Data, configuration: Data?) -> USBConnectionSpeed {
        let speeds: [(USBConnectionSpeed, Int)] = [
            (.low, 2), (.full, 1), (.high, 3), (.superSpeed, 4), (.superSpeedPlus, 5), (.superSpeedPlus, 6),
        ]
        for (speed, value) in speeds {
            let matching = IOUSBHostDevice.__createMatchingDictionary(
                withVendorID: nil, productID: nil, bcdDevice: nil, deviceClass: nil, deviceSubclass: nil,
                deviceProtocol: nil, speed: NSNumber(value: value), productIDArray: nil
            ).takeRetainedValue()
            (matching as NSMutableDictionary)[kIORegistryEntryIDKey] = NSNumber(value: registryID)
            let service = IOServiceGetMatchingService(kIOMainPortDefault, matching)
            if service != IO_OBJECT_NULL {
                IOObjectRelease(service)
                return speed
            }
        }
        return speed(described: descriptor, configuration: configuration)
    }

    // What the descriptors tell (ADR-0191 point 2): SuperSpeed by an endpoint 0 of 2^9 bytes on USB 3, high or full by
    // the bulk endpoints; else full speed, since an endpoint 0 of 64 bytes is full speed's as well as high speed's.
    static func speed(described descriptor: Data, configuration: Data?) -> USBConnectionSpeed {
        let described =
            (try? USBDescriptors(device: descriptor, configuration: configuration))
            ?? (try? USBDescriptors(device: descriptor, configuration: nil))
        switch described?.speed {
        case .superSpeed: return .superSpeed
        case .high: return .high
        case .full, nil: return .full
        }
    }

    // What an IN transfer read, or nothing for an OUT one.
    static func result(_ status: IOReturn, _ buffer: IOBuffer?, _ transferred: Int) -> Result<Data, USBHostFailure> {
        if let failure = failure(status) { return .failure(failure) }
        guard let data = buffer?.data else { return .success(Data()) }
        return .success(Data(bytes: data.bytes, count: min(transferred, data.length)))
    }

    static func failure(_ error: any Error) -> USBHostFailure {
        let error = error as NSError
        guard error.domain == IOUSBHostErrorDomain || error.domain == NSMachErrorDomain else {
            return .failed(Int32(truncatingIfNeeded: error.code))
        }
        return failure(IOReturn(truncatingIfNeeded: error.code)) ?? .failed(0)
    }

    // IOKit's return codes, USB's own among them, which are macros: kUSBHostReturnPipeStalled, kIOUSBPipeStalled and
    // kIOUSBTransactionTimeout. A short read is no failure.
    static func failure(_ status: IOReturn) -> USBHostFailure? {
        func code(_ value: some BinaryInteger) -> UInt32 { UInt32(truncatingIfNeeded: value) }
        switch code(status) {
        case code(kIOReturnSuccess), code(kIOReturnUnderrun): return nil
        case 0xE000_5000, 0xE000_404F: return .stalled
        case code(kIOReturnOverrun): return .overrun
        case code(kIOReturnNotReady): return .notReady
        case code(kIOReturnNoDevice), code(kIOReturnOffline), code(kIOReturnNotAttached): return .gone
        case code(kIOReturnNotResponding), code(kIOReturnTimeout), 0xE000_4051: return .notResponding
        case code(kIOReturnAborted): return .aborted
        default: return .failed(status)
        }
    }
}

// A transfer's buffer, which IOUSBHost fills or reads until its completion runs and nothing touches meanwhile.
final class IOBuffer: @unchecked Sendable {
    let data: NSMutableData?

    init(_ data: NSMutableData?) {
        self.data = data
    }
}

@available(macOS 27.0, *)
private final class HostInterface: USBHostInterface, @unchecked Sendable {
    private let interface: IOUSBHostInterface
    private let queue: DispatchQueue

    init(interface: IOUSBHostInterface, queue: DispatchQueue) {
        self.interface = interface
        self.queue = queue
    }

    func selectAlternateSetting(_ alternate: UInt8) throws(USBHostFailure) {
        do {
            try interface.selectAlternateSetting(Int(alternate))
        } catch {
            throw IOUSBHostConnection.failure(error)
        }
    }

    func pipe(_ address: UInt8) throws(USBHostFailure) -> any USBHostPipe {
        do {
            return HostPipe(pipe: try interface.copyPipe(withAddress: Int(address)), queue: queue)
        } catch {
            throw IOUSBHostConnection.failure(error)
        }
    }

    func close() {
        interface.destroy()
    }
}

@available(macOS 27.0, *)
private final class HostPipe: USBHostPipe, @unchecked Sendable {
    private let pipe: IOUSBHostPipe
    private let queue: DispatchQueue

    init(pipe: IOUSBHostPipe, queue: DispatchQueue) {
        self.pipe = pipe
        self.queue = queue
    }

    // No timeout: a bulk or interrupt endpoint answers when it has data, and interrupt pipes take none.
    func read(_ length: Int, completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void) {
        enqueue(IOBuffer(length == 0 ? nil : NSMutableData(length: length)), isIn: true, completion: completion)
    }

    func write(_ data: Data, completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void) {
        enqueue(IOBuffer(data.isEmpty ? nil : NSMutableData(data: data)), isIn: false, completion: completion)
    }

    private func enqueue(
        _ buffer: IOBuffer, isIn: Bool, completion: @escaping @Sendable (Result<Data, USBHostFailure>) -> Void
    ) {
        do {
            try pipe.enqueueIORequest(with: buffer.data, completionTimeout: 0) { status, transferred in
                completion(IOUSBHostConnection.result(status, isIn ? buffer : nil, transferred))
            }
        } catch {
            let failure = IOUSBHostConnection.failure(error)
            queue.async { completion(.failure(failure)) }
        }
    }

    func clearStall() throws(USBHostFailure) {
        do {
            try pipe.clearStall()
        } catch {
            throw IOUSBHostConnection.failure(error)
        }
    }

    func readIsochronous(_ lengths: [Int], frame: UInt64, completion: @escaping USBIsochronousCompletion) {
        enqueueIsochronous(lengths, packets: nil, frame: frame, completion: completion)
    }

    func writeIsochronous(_ packets: [Data], frame: UInt64, completion: @escaping USBIsochronousCompletion) {
        enqueueIsochronous(packets.map(\.count), packets: packets, frame: frame, completion: completion)
    }

    // One transaction a service interval, each at its offset in one buffer; the list and the buffer live until the
    // completion, which reads each transaction's status and count.
    private func enqueueIsochronous(
        _ lengths: [Int], packets: [Data]?, frame: UInt64, completion: @escaping USBIsochronousCompletion
    ) {
        let total = lengths.reduce(0, +)
        let buffer = IOBuffer(NSMutableData(length: max(total, 1)))
        let list = TransactionList(count: lengths.count)
        var offset = 0
        for (index, length) in lengths.enumerated() {
            if let packets, let bytes = buffer.data?.mutableBytes {
                packets[index].copyBytes(
                    to: bytes.advanced(by: offset).assumingMemoryBound(to: UInt8.self), count: length)
            }
            list.transactions[index] = IOUSBHostIsochronousTransaction(
                status: 0, requestCount: UInt32(length), offset: UInt32(offset), completeCount: 0, timeStamp: 0,
                options: [])
            offset += length
        }
        guard let data = buffer.data else {
            queue.async { completion(.failure(.failed(0))) }
            return
        }
        let isIn = packets == nil
        do {
            try pipe.enqueueIORequest(
                with: data, transactionList: list.transactions, transactionListCount: lengths.count,
                firstFrameNumber: frame, options: []
            ) { status, transactions in
                completion(Self.isochronousResult(status, transactions, list.count, isIn ? buffer : nil))
            }
        } catch {
            let failure = IOUSBHostConnection.failure(error)
            queue.async { completion(.failure(failure)) }
        }
    }

    // A device that left or an aborted pipe fails the transfer whole; otherwise each transaction has its own status,
    // and a short one its count.
    private static func isochronousResult(
        _ status: IOReturn, _ transactions: UnsafeMutablePointer<IOUSBHostIsochronousTransaction>, _ count: Int,
        _ buffer: IOBuffer?
    ) -> Result<[Result<Data, USBHostFailure>], USBHostFailure> {
        if let failure = IOUSBHostConnection.failure(status), failure == .gone || failure == .aborted {
            return .failure(failure)
        }
        return .success(
            (0..<count).map { index in
                let transaction = transactions[index]
                let read = IOUSBHostConnection.result(transaction.status, nil, 0)
                guard case .success = read else { return read }
                guard let data = buffer?.data else { return .success(Data()) }
                let start = min(Int(transaction.offset), data.length)
                let length = min(Int(transaction.completeCount), Int(transaction.requestCount), data.length - start)
                return .success(Data(bytes: data.bytes.advanced(by: start), count: length))
            })
    }
}

// An isochronous transfer's transactions, which IOUSBHost reads and fills until its completion runs.
private final class TransactionList: @unchecked Sendable {
    let transactions: UnsafeMutablePointer<IOUSBHostIsochronousTransaction>
    let count: Int

    init(count: Int) {
        self.count = count
        transactions = .allocate(capacity: max(count, 1))
        transactions.initialize(repeating: IOUSBHostIsochronousTransaction(), count: max(count, 1))
    }

    deinit {
        transactions.deallocate()
    }
}
