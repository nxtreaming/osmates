import Foundation
import OSMatesTesting
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The security key's USB side: HID with the FIDO usage page, whose 64-byte reports go to the link and back
// (CTAP 2.1, 11.2.8; ADR-0199).
@Suite(.timeLimit(.minutes(1))) struct USBSecurityKeyTests {
    final class Wakes: Sendable {
        let count = Mutex(0)
    }

    let link = FakeSecurityKeyLink()
    let wakes = Wakes()
    let device: USBSecurityKey

    init() {
        device = USBSecurityKey(link: link, serial: "0123456789AB")
        let wakes = wakes
        device.connect { wakes.count.withLock { $0 += 1 } }
    }

    func get(_ type: UInt8, index: UInt8 = 0, length: UInt16 = 255) -> Data? {
        device.control(
            USBSetup(requestType: 0x80, request: 0x06, value: UInt16(type) << 8 | UInt16(index), length: length),
            data: Data())
    }

    func configure() {
        #expect(device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data()) == Data())
    }

    @Test func describesAFullSpeedHIDWithTwoInterruptEndpoints() throws {
        let deviceDescriptor = try #require(get(1))
        #expect(deviceDescriptor.count == 18)
        #expect(deviceDescriptor[7] == 64)
        #expect(deviceDescriptor[8] == 0x09 && deviceDescriptor[9] == 0x12 && deviceDescriptor[10] == 0x08)
        let configuration = try #require(get(2))
        #expect(Int(configuration[2]) | Int(configuration[3]) << 8 == configuration.count)
        // The interface: two endpoints, HID, no subclass, no protocol (11.2.8.1).
        #expect(Array(configuration[9..<18]) == [9, 4, 0, 0, 2, 3, 0, 0, 0])
        // The HID descriptor names the report descriptor and its length.
        #expect(Array(configuration[18..<27]) == [9, 0x21, 0x11, 0x01, 0, 1, 0x22, 34, 0])
        #expect(Array(configuration[27..<34]) == [7, 5, 0x01, 3, 64, 0, 5])
        #expect(Array(configuration[34..<41]) == [7, 5, 0x81, 3, 64, 0, 5])
        #expect(device.speed == USBSpeed.full)
        #expect(get(3, index: 2) == USBDescriptor.string(2, of: ["OSMates", "OSMates Security Key", "0123456789AB"]))
    }

    // 11.2.8.2: usage page 0xF1D0, usage 1, and 64-byte input and output reports.
    @Test func carriesTheFIDOUsagePage() throws {
        let report = try #require(
            device.control(USBSetup(requestType: 0x81, request: 0x06, value: 0x2200, length: 255), data: Data()))
        #expect(Array(report.prefix(7)) == [0x06, 0xD0, 0xF1, 0x09, 0x01, 0xA1, 0x01])
        #expect(report.range(of: Data([0x09, 0x20])) != nil && report.range(of: Data([0x09, 0x21])) != nil)
        #expect(report.range(of: Data([0x95, 0x40, 0x81, 0x02])) != nil)
        #expect(report.range(of: Data([0x95, 0x40, 0x91, 0x02])) != nil)
        #expect(report.last == 0xC0)
    }

    @Test func passesReportsBothWays() {
        #expect(device.transferOut(endpoint: 1, data: Data(count: 64)) == .pending)
        link.reply(Data(repeating: 1, count: 64))
        #expect(!device.hasInput)
        configure()
        let reports = Data(repeating: 2, count: 64) + Data(repeating: 3, count: 64)
        #expect(device.transferOut(endpoint: 1, data: reports) == .completed(Data()))
        #expect(link.received == [Data(repeating: 2, count: 64), Data(repeating: 3, count: 64)])
        #expect(device.transferIn(endpoint: 1, length: 64) == .pending)
        link.reply(Data(repeating: 4, count: 64))
        #expect(device.hasInput)
        #expect(wakes.count.withLock { $0 } == 1)
        #expect(device.transferIn(endpoint: 1, length: 64) == .completed(Data(repeating: 4, count: 64)))
        #expect(device.transferOut(endpoint: 2, data: Data(count: 64)) == .stalled)
        // SET_REPORT's output report goes the same way (HID 1.11, 7.2.2).
        let setReport = USBSetup(requestType: 0x21, request: 0x09, value: 0x0200, length: 64)
        #expect(device.control(setReport, data: Data(repeating: 5, count: 64)) == Data())
        #expect(link.received.last == Data(repeating: 5, count: 64))
        #expect(device.control(setReport, data: Data(count: 8)) == nil)
    }

    @Test func stallsAHaltedEndpoint() {
        configure()
        let halt = USBSetup(requestType: 0x02, request: 0x03, value: 0, index: 0x81)
        #expect(device.control(halt, data: Data()) == Data())
        link.reply(Data(count: 64))
        #expect(device.transferIn(endpoint: 1, length: 64) == .stalled)
    }

    @Test func endsItsTransactionsAtAResetAndASave() throws {
        configure()
        link.reply(Data(count: 64))
        device.reset()
        #expect(link.resets == 1)
        #expect(!device.hasInput)
        configure()
        link.reply(Data(count: 64))
        let saved = try device.capture()
        let restored = USBSecurityKey(link: link, serial: "0123456789AB")
        try restored.restore(saved)
        #expect(link.resets == 2)
        #expect(!restored.hasInput)
        #expect(restored.transferOut(endpoint: 1, data: Data(count: 64)) == .completed(Data()))
        #expect(throws: HypervisorError.self) { try restored.restore(.stateless) }
        device.stop()
        #expect(link.isStopped)
    }
}
