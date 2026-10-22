import Darwin
import Foundation
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Drives the port as usbser.sys and a program in the guest do, against a host process at the socket's other end.
@Suite struct USBSerialPortTests {
    let port = USBSerialPort(serial: "0123456789AB")

    func request(
        _ type: UInt8, _ request: UInt8, value: UInt16 = 0, index: UInt16 = 0, length: UInt16 = 0, data: [UInt8] = []
    ) -> [UInt8]? {
        port.control(
            USBSetup(requestType: type, request: request, value: value, index: index, length: length), data: Data(data)
        ).map { [UInt8]($0) }
    }

    // Configures the device and raises DTR, as a program that opens the port does.
    func programWaits() {
        #expect(request(0x00, 0x09, value: 1) != nil)
        #expect(request(0x21, 0x22, value: 0b11) != nil)
    }

    func notification() -> [UInt8]? {
        guard case .completed(let data) = port.transferIn(endpoint: 3, length: 16) else { return nil }
        return [UInt8](data)
    }

    // What the guest reads, once the port has it.
    func guestReads(_ count: Int) -> [UInt8] {
        var received: [UInt8] = []
        let deadline = Date.now.addingTimeInterval(5)
        while received.count < count, Date.now < deadline {
            if case .completed(let data) = port.transferIn(endpoint: 1, length: 1 << 20) {
                received += data
            } else {
                Thread.sleep(forTimeInterval: 0.01)
            }
        }
        return received
    }

    // Not DispatchQueue.global(): it starts nothing while synchronous tests hold a cooperative thread per CPU.
    func hostWrites(_ data: Data, to host: FileHandle) {
        Thread { try? host.write(contentsOf: data) }.start()
    }

    static let connected: [UInt8] = [0xA1, 0x20, 0, 0, 0, 0, 2, 0, 0b11, 0]
    static let disconnected: [UInt8] = [0xA1, 0x20, 0, 0, 0, 0, 2, 0, 0, 0]

    // MARK: - Tests

    @Test func takesQueuedBytesInOrderAcrossWhatWasAppended() {
        var queue = USBSerialPort.ByteQueue()
        queue.append(Data([1, 2, 3]))
        queue.append(Data())
        queue.append(Data([4, 5, 6, 7]))

        #expect(queue.count == 7)
        #expect(queue.take(upTo: 2) == Data([1, 2]))
        #expect(queue.take(upTo: 3) == Data([3, 4, 5]))
        #expect(queue.count == 2 && !queue.isEmpty)
        #expect(queue.take(upTo: 100) == Data([6, 7]))
        #expect(queue.isEmpty && queue.take(upTo: 1).isEmpty)
    }

    @Test func describesOneACMFunctionOfTwoInterfaces() throws {
        let device = try #require(request(0x80, 0x06, value: 0x0100, length: 18))
        #expect(Array(device[2..<8]) == [0x00, 0x02, 0xEF, 0x02, 0x01, 64], "interfaces associated by a descriptor")
        #expect(Array(device[8..<12]) == [0x09, 0x12, 0x05, 0x00])

        let configuration = try #require(request(0x80, 0x06, value: 0x0200, length: 255))
        #expect(configuration.count == 75)
        #expect(Array(configuration[2..<5]) == [75, 0, 2], "75 bytes, two interfaces")
        #expect(Array(configuration[9..<17]) == [8, 0x0B, 0, 2, 0x02, 0x02, 0x00, 2], "the association")
        #expect(Array(configuration[17..<26]) == [9, 4, 0, 0, 1, 0x02, 0x02, 0x00, 2], "communications, ACM")
        #expect(Array(configuration[26..<31]) == [5, 0x24, 0x00, 0x20, 0x01], "header, CDC 1.2")
        #expect(Array(configuration[31..<36]) == [5, 0x24, 0x01, 0x00, 1], "no call management")
        #expect(Array(configuration[36..<40]) == [4, 0x24, 0x02, 0x02], "line coding, control lines, serial state")
        #expect(Array(configuration[40..<45]) == [5, 0x24, 0x06, 0, 1], "union of interfaces 0 and 1")
        #expect(Array(configuration[45..<52]) == [7, 5, 0x83, 3, 16, 0, 9], "notifications")
        #expect(Array(configuration[52..<61]) == [9, 4, 1, 0, 2, 0x0A, 0x00, 0x00, 0], "data")
        #expect(Array(configuration[61..<75]) == [7, 5, 0x81, 2, 0, 2, 0, 7, 5, 0x02, 2, 0, 2, 0])

        let serial = try #require(request(0x80, 0x06, value: 0x0303, length: 255))
        #expect(serial == [26, 3] + "0123456789AB".utf8.flatMap { [$0, 0] })
        let fullSpeed = try #require(request(0x80, 0x06, value: 0x0700, length: 255))
        #expect(Array(fullSpeed[61..<75]) == [7, 5, 0x81, 2, 64, 0, 0, 7, 5, 0x02, 2, 64, 0, 0])
    }

    @Test func keepsTheLineCodingItIsGiven() {
        #expect(request(0xA1, 0x21, length: 7) == [0x00, 0xC2, 0x01, 0x00, 0, 0, 8], "115200 8N1")
        #expect(request(0x21, 0x20, length: 7, data: [0x80, 0x25, 0, 0, 2, 2, 7]) == [])
        #expect(request(0xA1, 0x21, length: 7) == [0x80, 0x25, 0, 0, 2, 2, 7])
        #expect(request(0x21, 0x20, length: 6, data: [0x80, 0x25, 0, 0, 2, 2]) == nil)
        // No break, and a control protocol of none: commands are taken, and no response is ever ready.
        #expect(request(0x21, 0x23, value: 100) == nil)
        #expect(request(0x21, 0x00, length: 4, data: [0x41, 0x54, 0x0D, 0x0A]) == [])
        #expect(request(0xA1, 0x01, length: 64) == [])
        #expect(
            request(0x21, 0x20, index: 1, length: 7, data: [0x80, 0x25, 0, 0, 2, 2, 7]) == nil, "not the data interface"
        )
    }

    @Test func opensOnlyWhileAProgramWaits() throws {
        #expect(throws: HypervisorError.self) { try port.open() }
        #expect(request(0x00, 0x09, value: 1) != nil)
        #expect(throws: HypervisorError.self) { try port.open() }
        #expect(request(0x21, 0x22, value: 0b01) != nil)
        let host = try port.open()
        defer { try? host.close() }
        #expect(notification() == Self.connected, "DCD and DSR")
        #expect(throws: HypervisorError.self, "one connection at a time") { try port.open() }
    }

    @Test func carriesBytesBothWays() throws {
        programWaits()
        let host = try port.open()
        defer { try? host.close() }
        let message = Data((0..<300_000).map { UInt8(truncatingIfNeeded: $0 * 7) })
        hostWrites(message, to: host)
        #expect(guestReads(message.count) == [UInt8](message))

        let reply = Data((0..<70_000).map { UInt8(truncatingIfNeeded: $0 * 13) })
        #expect(port.transferOut(endpoint: 2, data: reply.prefix(40_000)) == .completed(Data()))
        #expect(port.transferOut(endpoint: 2, data: reply.dropFirst(40_000)) == .completed(Data()))
        var read = Data()
        while read.count < reply.count, let part = try host.read(upToCount: reply.count - read.count), !part.isEmpty {
            read += part
        }
        #expect(read == reply)
    }

    // The host hanging up drops the carrier; the next connection waits for the program to let go and wait again.
    @Test func aHostThatHangsUpDropsTheCarrier() throws {
        programWaits()
        var host: FileHandle? = try port.open()
        #expect(notification() == Self.connected)
        try host?.close()
        host = nil
        let deadline = Date.now.addingTimeInterval(5)
        var dropped: [UInt8]?
        while dropped == nil, Date.now < deadline {
            dropped = notification()
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(dropped == Self.disconnected)
        // Nothing reaches a host while there is no carrier.
        #expect(port.transferOut(endpoint: 2, data: Data([1, 2, 3])) == .completed(Data()))
        #expect(throws: HypervisorError.self) { try port.open() }
        #expect(request(0x21, 0x22, value: 0) != nil)
        #expect(request(0x21, 0x22, value: 1) != nil)
        let next = try port.open()
        defer { try? next.close() }
        hostWrites(Data([9]), to: next)
        #expect(guestReads(1) == [9], "only what the new host sent")
    }

    // A program that lets go of the port, or closes it, ends the connection for the host.
    @Test func aProgramThatLetsGoEndsTheConnection() throws {
        programWaits()
        let host = try port.open()
        defer { try? host.close() }
        #expect(request(0x21, 0x22, value: 0) != nil)
        #expect((try host.readToEnd() ?? Data()).isEmpty)
    }

    // The pumps call the port's wake from their own threads, which run at the vCPUs' QoS (ADR-0070).
    @Test func pumpsAtUserInitiatedQoS() throws {
        let wakes = Mutex<[String: DispatchQoS.QoSClass?]>([:])
        port.connect {
            guard let name = Thread.current.name, name.hasPrefix("Serial port") else { return }
            wakes.withLock { $0[name] = DispatchQoS.QoSClass(rawValue: qos_class_self()) }
        }
        programWaits()
        let host = try port.open()
        defer { try? host.close() }
        hostWrites(Data([1]), to: host)
        #expect(guestReads(1) == [1])
        #expect(port.transferOut(endpoint: 2, data: Data([2])) == .completed(Data()))
        #expect(try host.read(upToCount: 1) == Data([2]))
        let deadline = Date.now.addingTimeInterval(5)
        while wakes.withLock({ $0.count }) < 2, Date.now < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        #expect(wakes.withLock { $0 } == ["Serial port in": .userInitiated, "Serial port out": .userInitiated])
    }

    @Test func aResetEndsTheConnection() throws {
        programWaits()
        let host = try port.open()
        defer { try? host.close() }
        port.reset()
        #expect((try host.readToEnd() ?? Data()).isEmpty)
        #expect(port.transferIn(endpoint: 1, length: 64) == .pending, "unconfigured")
    }
}
