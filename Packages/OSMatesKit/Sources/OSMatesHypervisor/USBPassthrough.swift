import Foundation
import OSMatesApplication
import OSMatesDomain
import Synchronization
import os

// A USB device of the Mac on a port of the engine's xHCI controller (ADR-0192). The guest's requests and transfers go
// to the device through the connection AccessoryAccess opened for this worker, and finish when the device answers:
// until then the controller's TD waits, and the answer wakes the port. What changes the device's configuration goes
// through the Mac's stack on the device's own queue, never on a vCPU or with the controller's lock held. Each
// isochronous endpoint streams through a bounded ring at the Mac's frames, which the guest's TDs drain or fill at
// theirs (ADR-0208).
final class USBPassthroughDevice: USBIsochronousDevice, @unchecked Sendable {
    // An interface the Mac is still setting up answers `notReady`: the device is asked GET_STATUS until it answers,
    // and the interface opened again, this many times at most.
    static let openAttempts = 5
    static let readyPolls = 40
    static let readyPause = Duration.milliseconds(25)
    private static let logger = Logger(subsystem: "com.osmates.OSMates", category: "hypervisor")

    let registryID: UInt64
    let speed: UInt32
    private let name: String
    private let connection: any USBHostConnection
    private let descriptors: USBPassthroughDescriptors
    private let perform: @Sendable (@escaping @Sendable () -> Void) -> Void
    private let pause: @Sendable (Duration) -> Void
    private let notice: @Sendable (String) -> Void
    // Guards `state`; nothing is called on the connection or the wake with it held.
    private let lock = NSLock()
    private var state = State()

    private struct State {
        var wake: (@Sendable () -> Void)?
        // Each reset and the stop start a new one: what an earlier one started finishes nothing.
        var generation = 0
        var isStopped = false
        // The guest's view: SET_CONFIGURATION's value, each interface's alternate setting, DEVICE_REMOTE_WAKEUP.
        var configuration: UInt8 = 0
        var alternates: [UInt8: UInt8] = [:]
        var remoteWakeup = false
        // The Mac's: the configuration's interfaces, and the pipes of their current alternate settings by address.
        var interfaces: [UInt8: any USBHostInterface] = [:]
        var pipes: [UInt8: any USBHostPipe] = [:]
        var streams: [UInt8: Stream] = [:]
        // The control request under way or answered, and each endpoint's transfer, by address.
        var request: Exchange?
        var transfers: [UInt8: Exchange] = [:]
        // Kept across a reset, so that a late completion never names an exchange or stream started after it.
        var serial = 0
    }

    // An isochronous endpoint of a current alternate setting: its pipe, nil where the Mac refused one, and its ring.
    private struct Stream {
        var serial: Int
        var endpoint: USBIsochronousEndpoint
        var pipe: (any USBHostPipe)?
        var stream: IsochronousStream
        // A refill waits on the device's queue.
        var isRefilling = false
    }

    // A request or transfer the device started, which the same request or the next TD on its endpoint takes once its
    // result came.
    private struct Exchange {
        var serial: Int
        var setup: USBSetup?
        // An OUT one's data.
        var data: Data
        var result: USBTransfer?
    }

    // `perform` runs work that waits on the Mac's stack, in order; `pause` waits between the readiness polls.
    init(
        registryID: UInt64, name: String, connection: any USBHostConnection, descriptors: USBPassthroughDescriptors,
        perform: @escaping @Sendable (@escaping @Sendable () -> Void) -> Void,
        pause: @escaping @Sendable (Duration) -> Void = { Thread.sleep(forTimeInterval: $0 / .seconds(1)) },
        notice: (@Sendable (String) -> Void)? = nil
    ) {
        self.registryID = registryID
        self.name = name
        self.connection = connection
        self.descriptors = descriptors
        self.perform = perform
        self.pause = pause
        self.notice = notice ?? { Self.logger.notice("\($0, privacy: .public)") }
        speed = Self.speed(connection.speed)
    }

    // The protocol speed IDs of a USB 2.0 port, and SuperSpeed on a USB 3.0 one, faster links among it.
    static func speed(_ speed: USBConnectionSpeed) -> UInt32 {
        switch speed {
        case .full: 1
        case .low: 2
        case .high: USBSpeed.high
        case .superSpeed, .superSpeedPlus: 4
        }
    }

    func connect(wake: @escaping @Sendable () -> Void) {
        lock.withLock { state.wake = wake }
    }

    var isRemoteWakeupEnabled: Bool {
        lock.withLock { state.remoteWakeup }
    }

    var classes: [USBClassCode] {
        descriptors.classes
    }

    // An IN transfer whose data came and waits for its TD.
    var hasInput: Bool {
        lock.withLock { state.transfers.contains { $0.key & 0x80 != 0 && $0.value.result != nil } }
    }

    // A port reset: the guest starts over with an unconfigured device, and the Mac's interfaces end with what they
    // had under way. The device stays configured on the Mac until the guest's next SET_CONFIGURATION.
    func reset() {
        let interfaces = lock.withLock { () -> [any USBHostInterface] in
            let interfaces = Array(state.interfaces.values)
            state = State(
                wake: state.wake, generation: state.generation + 1, isStopped: state.isStopped, serial: state.serial)
            return interfaces
        }
        guard !interfaces.isEmpty else { return }
        perform {
            for interface in interfaces {
                interface.close()
            }
        }
    }

    // Unplugged, or the machine stopped: the device goes back to macOS, once.
    func stop() {
        let interfaces = lock.withLock { () -> [any USBHostInterface]? in
            guard !state.isStopped else { return nil }
            let interfaces = Array(state.interfaces.values)
            state = State(generation: state.generation + 1, isStopped: true, serial: state.serial)
            return interfaces
        }
        guard let interfaces else { return }
        let connection = connection
        perform {
            for interface in interfaces {
                interface.close()
            }
            connection.close()
        }
    }

    // MARK: - Control transfers

    private enum Step {
        case answer(USBTransfer)
        case start(serial: Int, generation: Int)
    }

    func controlTransfer(_ setup: USBSetup, data: Data) -> USBTransfer {
        let step = lock.withLock { () -> Step in
            guard !state.isStopped else { return .answer(.failed(.transaction)) }
            if let request = state.request {
                if request.setup == setup, request.data == data {
                    guard let result = request.result else { return .answer(.pending) }
                    state.request = nil
                    return .answer(Self.cut(result, to: setup))
                }
                // One the guest gave up on: under way, it finishes first; answered, its answer goes.
                guard request.result != nil else { return .answer(.pending) }
                state.request = nil
            }
            if let answer = answer(setup) { return .answer(Self.cut(answer, to: setup)) }
            state.serial += 1
            state.request = Exchange(serial: state.serial, setup: setup, data: data)
            return .start(serial: state.serial, generation: state.generation)
        }
        switch step {
        case .answer(let transfer):
            return transfer
        case .start(let serial, let generation):
            start(setup, data: data, serial: serial, generation: generation)
            return .pending
        }
    }

    // With `lock` held: what the device's own state answers, as USB 2.0 9.4 and USB 3.2 9.4 have it; nil for a request
    // that goes to the device or through the Mac's stack. The device and configuration descriptors are the Mac's copy.
    private func answer(_ setup: USBSetup) -> USBTransfer? {
        let length = Int(setup.length)
        switch (setup.requestType, setup.request) {
        case (0x80, 0x06) where setup.value >> 8 == 0x01:
            return .completed(descriptors.device.prefix(length))
        case (0x80, 0x06) where setup.value >> 8 == 0x02:
            guard let configuration = descriptors.configuration(at: UInt8(setup.value & 0xFF)) else { return .stalled }
            return .completed(configuration.data.prefix(length))
        // The controller's Address Device gave the device its address; the Mac's stack keeps its own.
        case (0x00, 0x05):
            return .completed(Data())
        case (0x80, 0x08):
            return .completed(Data([state.configuration]))
        case (0x00, 0x09):
            let value = UInt8(truncatingIfNeeded: setup.value)
            return value == 0 || descriptors.configuration(value: value) != nil ? nil : .stalled
        case (0x81, 0x0A):
            guard state.configuration != 0, let alternate = state.alternates[UInt8(setup.index & 0xFF)] else {
                return .stalled
            }
            return .completed(Data([alternate]))
        case (0x01, 0x0B):
            let interface = UInt8(setup.index & 0xFF)
            let alternate = UInt8(truncatingIfNeeded: setup.value)
            guard let configuration = descriptors.configuration(value: state.configuration)?.parsed,
                configuration.interfaces.contains(where: { $0.number == interface && $0.alternate == alternate }),
                state.interfaces[interface] != nil
            else { return .stalled }
            return nil
        // DEVICE_REMOTE_WAKEUP is the guest's to set; the link's power and TEST_MODE stay the Mac's.
        case (0x00, 0x01), (0x00, 0x03):
            switch setup.value {
            case 1:
                state.remoteWakeup = setup.request == 0x03
                return .completed(Data())
            case 48, 49, 50: return .completed(Data())
            default: return .stalled
            }
        // FUNCTION_SUSPEND, the only interface feature (USB 3.2, 9.4.9).
        case (0x01, 0x01), (0x01, 0x03):
            return setup.value == 0 ? .completed(Data()) : .stalled
        // SET_SEL and SET_ISOCH_DELAY time the Mac's link, not the guest's.
        case (0x00, 0x30), (0x00, 0x31):
            return .completed(Data())
        case (0x00, 0x07), (0x82, 0x0C):
            return .stalled
        default:
            return nil
        }
    }

    // An IN request's reply is at most its wLength, a GET_CONFIGURATION or GET_INTERFACE of 0 bytes among them; the
    // Mac's stack reads no more for a forwarded one either.
    private static func cut(_ transfer: USBTransfer, to setup: USBSetup) -> USBTransfer {
        guard setup.isIn, case .completed(let data) = transfer else { return transfer }
        return .completed(data.prefix(Int(setup.length)))
    }

    // SET_CONFIGURATION, SET_INTERFACE and CLEAR_FEATURE(ENDPOINT_HALT) go through the Mac's stack, which keeps the
    // device's pipes; every other request goes to the device as the guest sent it.
    private func start(_ setup: USBSetup, data: Data, serial: Int, generation: Int) {
        switch (setup.requestType, setup.request) {
        case (0x00, 0x09):
            perform { [self] in
                finish(serial, configure(UInt8(truncatingIfNeeded: setup.value), generation: generation))
            }
        case (0x01, 0x0B):
            perform { [self] in
                let interface = UInt8(setup.index & 0xFF)
                let alternate = UInt8(truncatingIfNeeded: setup.value)
                finish(serial, select(alternate, of: interface, generation: generation))
            }
        case (0x02, 0x01) where setup.value == 0 && lock.withLock({ state.pipes[UInt8(setup.index & 0xFF)] != nil }):
            perform { [self] in
                finish(serial, clearHalt(UInt8(setup.index & 0xFF), generation: generation))
            }
        default:
            connection.request(USBDeviceRequest(setup), data: setup.isIn ? Data() : data) { [self] result in
                finish(serial, Self.transfer(result))
            }
        }
    }

    private func finish(_ serial: Int, _ transfer: USBTransfer) {
        let wake = lock.withLock { () -> (@Sendable () -> Void)? in
            guard state.request?.serial == serial, state.request?.result == nil else { return nil }
            state.request?.result = transfer
            return state.wake
        }
        wake?()
    }

    // On the device's queue: the interfaces of the configuration before end with it, and each interface of the new
    // one opens with the pipes of its alternate setting 0.
    private func configure(_ value: UInt8, generation: Int) -> USBTransfer {
        guard
            let before = lock.withLock({ () -> [any USBHostInterface]? in
                guard state.generation == generation else { return nil }
                defer {
                    state.interfaces = [:]
                    state.pipes = [:]
                    state.streams = [:]
                    state.transfers = [:]
                    state.alternates = [:]
                    state.configuration = 0
                }
                return Array(state.interfaces.values)
            })
        else { return .failed(.transaction) }
        for interface in before {
            interface.close()
        }
        var interfaces: [UInt8: any USBHostInterface] = [:]
        var pipes: [UInt8: any USBHostPipe] = [:]
        var streams: [UInt8: Stream] = [:]
        let parsed = descriptors.configuration(value: value)?.parsed
        do throws(USBHostFailure) {
            try connection.configure(value)
            for number in (parsed?.interfaces ?? []).map(\.number).uniqued() {
                let interface = try open(interface: number, generation: generation)
                interfaces[number] = interface
                let endpoints = self.endpoints(of: interface, number, alternate: 0, in: parsed)
                pipes.merge(endpoints.pipes) { $1 }
                streams.merge(endpoints.streams) { $1 }
            }
        } catch {
            for interface in interfaces.values {
                interface.close()
            }
            notice("\(name): configuration \(value) did not take: \(error)")
            return Self.transfer(.failure(error))
        }
        let kept = lock.withLock { () -> Bool in
            guard state.generation == generation else { return false }
            state.configuration = value
            state.interfaces = interfaces
            state.pipes = pipes
            state.streams = numbered(streams)
            state.alternates = Dictionary(uniqueKeysWithValues: interfaces.keys.map { ($0, 0) })
            return true
        }
        guard kept else {
            for interface in interfaces.values {
                interface.close()
            }
            return .failed(.transaction)
        }
        return .completed(Data())
    }

    // An interface the Mac answers `notReady` for opens once the device answers GET_STATUS again (ADR-0192).
    private func open(interface number: UInt8, generation: Int) throws(USBHostFailure) -> any USBHostInterface {
        var attempt = 1
        while true {
            do throws(USBHostFailure) {
                return try connection.openInterface(number)
            } catch .notReady where attempt < Self.openAttempts {
                attempt += 1
                try waitUntilReady(generation: generation)
            }
        }
    }

    // A device that settles a configuration may answer nothing for a while; one that left or broke answers no more.
    private func waitUntilReady(generation: Int) throws(USBHostFailure) {
        for _ in 0..<Self.readyPolls {
            pause(Self.readyPause)
            guard lock.withLock({ state.generation == generation }) else { throw .aborted }
            switch requestNow(.deviceStatus) {
            case .success:
                return
            case .failure(.notReady), .failure(.stalled), .failure(.aborted):
                continue
            case .failure(let failure):
                throw failure
            }
        }
        throw .notReady
    }

    private func requestNow(_ request: USBDeviceRequest) -> Result<Data, USBHostFailure> {
        let answered = DispatchSemaphore(value: 0)
        let result = Mutex<Result<Data, USBHostFailure>>(.failure(.aborted))
        connection.request(request, data: Data()) { answer in
            result.withLock { $0 = answer }
            answered.signal()
        }
        answered.wait()
        return result.withLock { $0 }
    }

    // The pipes of an alternate setting's endpoints, and a stream for each isochronous one that moves data: an
    // isochronous endpoint of no bytes, as a voice interface's alternate setting 0 has, reserves nothing and takes no
    // TD, nor does one past SuperSpeed's bytes. A pipe the Mac refuses is left out with a line, so that the guest's
    // transfers on it fail.
    private func endpoints(
        of interface: any USBHostInterface, _ number: UInt8, alternate: UInt8, in configuration: USBConfiguration?
    ) -> (pipes: [UInt8: any USBHostPipe], streams: [UInt8: Stream]) {
        var pipes: [UInt8: any USBHostPipe] = [:]
        var streams: [UInt8: Stream] = [:]
        let setting = configuration?.interfaces.first { $0.number == number && $0.alternate == alternate }
        for endpoint in setting?.endpoints ?? [] {
            let shape = endpoint.transfer == .isochronous ? IsochronousStream.Shape(endpoint, speed: speed) : nil
            if let shape {
                guard shape.payload > 0 else { continue }
                guard shape.payload <= IsochronousStream.Shape.largestPayload else {
                    notice(
                        "\(name): endpoint \(String(format: "0x%02X", endpoint.address)) moves \(shape.payload) bytes "
                            + "an interval, more than \(IsochronousStream.Shape.largestPayload)")
                    continue
                }
            }
            var pipe: (any USBHostPipe)?
            do throws(USBHostFailure) {
                pipe = try interface.pipe(endpoint.address)
            } catch {
                notice("\(name): endpoint \(String(format: "0x%02X", endpoint.address)) has no pipe: \(error)")
            }
            if let shape {
                streams[endpoint.address] = Stream(
                    serial: 0, endpoint: USBIsochronousEndpoint(interval: shape.period, packetSize: shape.payload),
                    pipe: pipe, stream: IsochronousStream(shape))
            } else if let pipe {
                pipes[endpoint.address] = pipe
            }
        }
        return (pipes, streams)
    }

    // With `lock` held: each new stream gets a serial of its own, which its transfers' completions name.
    private func numbered(_ streams: [UInt8: Stream]) -> [UInt8: Stream] {
        streams.mapValues { stream in
            var stream = stream
            state.serial += 1
            stream.serial = state.serial
            return stream
        }
    }

    // On the device's queue: the interface's pipes end, and those of the new setting replace them.
    private func select(_ alternate: UInt8, of number: UInt8, generation: Int) -> USBTransfer {
        let parsed = descriptors.configuration(value: lock.withLock { state.configuration })?.parsed
        let addresses = Set(
            parsed?.interfaces.filter { $0.number == number }.flatMap(\.endpoints).map(\.address) ?? [])
        guard
            let interface = lock.withLock({ () -> (any USBHostInterface)? in
                guard state.generation == generation else { return nil }
                for address in addresses {
                    state.pipes[address] = nil
                    state.streams[address] = nil
                    state.transfers[address] = nil
                }
                return state.interfaces[number]
            })
        else { return .failed(.transaction) }
        do throws(USBHostFailure) {
            try interface.selectAlternateSetting(alternate)
        } catch {
            return Self.transfer(.failure(error))
        }
        let endpoints = endpoints(of: interface, number, alternate: alternate, in: parsed)
        return lock.withLock {
            guard state.generation == generation else { return .failed(.transaction) }
            state.pipes.merge(endpoints.pipes) { $1 }
            state.streams.merge(numbered(endpoints.streams)) { $1 }
            state.alternates[number] = alternate
            return .completed(Data())
        }
    }

    // On the device's queue: the Mac's stack clears the halt and the data toggle, which a request of the guest's alone
    // would leave out of step with the pipe.
    private func clearHalt(_ address: UInt8, generation: Int) -> USBTransfer {
        guard
            let pipe = lock.withLock({ () -> (any USBHostPipe)? in
                guard state.generation == generation else { return nil }
                state.transfers[address] = nil
                return state.pipes[address]
            })
        else { return .failed(.transaction) }
        do throws(USBHostFailure) {
            try pipe.clearStall()
            return .completed(Data())
        } catch {
            return Self.transfer(.failure(error))
        }
    }

    // MARK: - Bulk and interrupt transfers

    func transferIn(endpoint: Int, length: Int) -> USBTransfer {
        transfer(UInt8(endpoint & 0x0F) | 0x80, length: length, data: nil)
    }

    func transferOut(endpoint: Int, data: Data) -> USBTransfer {
        transfer(UInt8(endpoint & 0x0F), length: data.count, data: data)
    }

    // A TD the device has started on gets its result; an IN one's data came for the TD that asked, which a TD with
    // less room takes as babble. An endpoint without a pipe answers nothing.
    private func transfer(_ address: UInt8, length: Int, data: Data?) -> USBTransfer {
        var started: (pipe: any USBHostPipe, serial: Int)?
        let answer = lock.withLock { () -> USBTransfer? in
            guard !state.isStopped else { return .failed(.transaction) }
            if let exchange = state.transfers[address] {
                guard let result = exchange.result else { return .pending }
                state.transfers[address] = nil
                // An OUT TD of other data is one the guest gave up on, and this one starts.
                if data == nil || data == exchange.data {
                    if data == nil, case .completed(let read) = result, read.count > length { return .failed(.babble) }
                    return result
                }
            }
            guard let pipe = state.pipes[address] else { return .failed(.transaction) }
            state.serial += 1
            state.transfers[address] = Exchange(serial: state.serial, data: data ?? Data())
            started = (pipe, state.serial)
            return nil
        }
        if let answer { return answer }
        guard let (pipe, serial) = started else { return .failed(.transaction) }
        let completion: @Sendable (Result<Data, USBHostFailure>) -> Void = { [self] result in
            finish(address, serial, Self.transfer(result))
        }
        if let data {
            pipe.write(data, completion: completion)
        } else {
            pipe.read(length, completion: completion)
        }
        return .pending
    }

    private func finish(_ address: UInt8, _ serial: Int, _ transfer: USBTransfer) {
        let wake = lock.withLock { () -> (@Sendable () -> Void)? in
            guard state.transfers[address]?.serial == serial, state.transfers[address]?.result == nil else {
                return nil
            }
            state.transfers[address]?.result = transfer
            return state.wake
        }
        wake?()
    }

    // MARK: - Isochronous transfers (ADR-0208)

    func isochronousEndpoints() -> [UInt8: USBIsochronousEndpoint] {
        lock.withLock { state.streams.mapValues(\.endpoint) }
    }

    // Nothing waits here: the Mac's transfers fill and drain the rings on the device's queue.
    func prepare() {}

    func isochronousIn(endpoint: UInt8, maximum: Int) -> USBIsochronousResult {
        exchange(endpoint) { $0.take() }
    }

    func isochronousOut(endpoint: UInt8, data: Data) -> USBIsochronousResult {
        exchange(endpoint) { $0.give(data) }
    }

    // The controller's own count of TDs whose time passed; the ring does not hear of them.
    func missedService(endpoint: UInt8, count: Int) {}

    // A TD at its time, with the controller's lock held: the ring alone answers, and a stream the guest now wants
    // starts on the device's queue. An endpoint without a pipe fails every packet, as a device that does not answer.
    private func exchange(
        _ address: UInt8, _ move: (inout IsochronousStream) -> USBIsochronousResult
    ) -> USBIsochronousResult {
        let (result, start) = lock.withLock { () -> (USBIsochronousResult, Int?) in
            guard !state.isStopped, var entry = state.streams[address], entry.pipe != nil else { return (.failed, nil) }
            let result = move(&entry.stream)
            var start: Int?
            if entry.stream.wantsStart, !entry.isRefilling {
                entry.isRefilling = true
                start = entry.serial
            }
            state.streams[address] = entry
            return (result, start)
        }
        if let start {
            perform { [self] in refill(address, serial: start) }
        }
        return result
    }

    // On the device's queue: the stream's next transfers, at the Mac's frames, in order.
    private func refill(_ address: UInt8, serial: Int) {
        let now = connection.currentFrame()
        let work = lock.withLock { () -> (any USBHostPipe, [IsochronousStream.Transfer])? in
            guard var entry = state.streams[address], entry.serial == serial, let pipe = entry.pipe else { return nil }
            entry.isRefilling = false
            let transfers = entry.stream.refill(now: now)
            state.streams[address] = entry
            return (pipe, transfers)
        }
        guard let (pipe, transfers) = work else { return }
        for transfer in transfers {
            let completion: USBIsochronousCompletion = { [self] result in
                completed(address, serial: serial, result)
            }
            if let packets = transfer.packets {
                pipe.writeIsochronous(packets, frame: transfer.frame, completion: completion)
            } else {
                pipe.readIsochronous(transfer.lengths, frame: transfer.frame, completion: completion)
            }
        }
    }

    private func completed(
        _ address: UInt8, serial: Int, _ result: Result<[Result<Data, USBHostFailure>], USBHostFailure>
    ) {
        let refills = lock.withLock { () -> Bool in
            guard var entry = state.streams[address], entry.serial == serial else { return false }
            let more = entry.stream.completed(result) && !entry.isRefilling
            if more {
                entry.isRefilling = true
            }
            state.streams[address] = entry
            return more
        }
        if refills {
            perform { [self] in refill(address, serial: serial) }
        }
    }

    // MARK: - Results and saved state

    // The bus's view of what the Mac's stack said: a STALL halts the endpoint, more data than room is babble, and
    // anything else is a device that did not answer.
    static func transfer(_ result: Result<Data, USBHostFailure>) -> USBTransfer {
        switch result {
        case .success(let data): .completed(data)
        case .failure(.stalled): .stalled
        case .failure(.overrun): .failed(.babble)
        case .failure: .failed(.transaction)
        }
    }

    // Saved memory never holds a device of the Mac's (ADR-0191).
    func capture() throws -> DeviceState {
        throw HypervisorError.unsupported("saving a machine with a USB device of the Mac's in it")
    }

    func restore(_ state: DeviceState) throws {
        throw HypervisorError.unsupported("restoring a USB device of the Mac's")
    }
}

// The device's descriptors as the Mac read them when it was attached: the guest reads these, and the device's pipes
// follow the configuration it then chooses (ADR-0192).
struct USBPassthroughDescriptors: Sendable {
    struct Configuration: Sendable {
        var data: Data
        // Nil for a set the parser refuses, which the guest may read but not choose.
        var parsed: USBConfiguration?
    }

    let device: Data
    let configurations: [Configuration]
    private let described: USBDescriptors

    // Throws for a device descriptor that does not parse.
    init(device: Data, configurations: [Data]) throws(USBDescriptorError) {
        described = try USBDescriptors(device: device, configuration: nil)
        self.device = device.prefix(USBDescriptors.deviceDescriptorLength)
        self.configurations = configurations.map { Configuration(data: $0, parsed: try? USBConfiguration($0)) }
    }

    // bNumConfigurations of them by index, up to the first the Mac cannot read, which may wait on the device.
    init(reading connection: any USBHostConnection) throws(USBDescriptorError) {
        let device = connection.deviceDescriptor
        let count = device.count >= USBDescriptors.deviceDescriptorLength ? Int(device[device.startIndex + 17]) : 0
        var configurations: [Data] = []
        for index in 0..<count {
            guard let configuration = connection.configurationDescriptor(at: UInt8(index)) else { break }
            configurations.append(configuration)
        }
        try self.init(device: device, configurations: configurations)
    }

    func configuration(at index: UInt8) -> Configuration? {
        configurations.indices.contains(Int(index)) ? configurations[Int(index)] : nil
    }

    func configuration(value: UInt8) -> Configuration? {
        configurations.first { $0.parsed?.value == value }
    }

    // The classes of the device and of every configuration the guest can choose, each once (ADR-0086 decision 17).
    var classes: [USBClassCode] {
        var seen = described.classes
        for parsed in configurations.compactMap(\.parsed) {
            var configured = described
            configured.configuration = parsed
            for code in configured.classes where !seen.contains(code) {
                seen.append(code)
            }
        }
        return seen
    }
}

extension USBDeviceRequest {
    init(_ setup: USBSetup) {
        self.init(
            requestType: setup.requestType, request: setup.request, value: setup.value, index: setup.index,
            length: setup.length)
    }
}

extension Sequence where Element: Hashable {
    fileprivate func uniqued() -> [Element] {
        var seen: Set<Element> = []
        return filter { seen.insert($0).inserted }
    }
}
