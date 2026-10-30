import Foundation
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// Remote wakeup as USB 2.0 chapter 9 gives it to the keyboard and the tablet (ADR-0059).
@Suite struct USBHIDDeviceTests {
    final class Notices: Sendable {
        let lines = Mutex<[String]>([])
    }

    let notices = Notices()
    let keyboard: USBHIDDevice

    init() {
        let notices = notices
        keyboard = USBHIDDevice(.keyboard) { line in notices.lines.withLock { $0.append(line) } }
    }

    static let getStatus = USBSetup(requestType: 0x80, request: 0x00, length: 2)
    static let setConfiguration = USBSetup(requestType: 0x00, request: 0x09, value: 1)

    static func feature(_ request: UInt8, value: UInt16 = 1) -> USBSetup {
        USBSetup(requestType: 0x00, request: request, value: value)
    }

    static func isStall(_ reply: USBStandardRequests.Reply) -> Bool {
        if case .stall = reply { return true }
        return false
    }

    func status(of device: USBHIDDevice) -> Data? {
        device.control(Self.getStatus, data: Data())
    }

    func configured(armed: Bool) -> USBHIDDevice {
        _ = keyboard.control(Self.setConfiguration, data: Data())
        if armed {
            _ = keyboard.control(Self.feature(0x03), data: Data())
        }
        return keyboard
    }

    @Test func declaresRemoteWakeup() throws {
        for profile in [USBHIDDevice.Profile.keyboard, .tablet, .mouse] {
            let descriptor = try #require(
                USBHIDDevice(profile).control(
                    USBSetup(requestType: 0x80, request: 0x06, value: 0x0200, length: 255), data: Data()))
            #expect(descriptor[7] == 0xA0, "\(profile.name): bus powered with remote wakeup")
            #expect(descriptor[8] == 50, "\(profile.name): 100 mA")
        }
    }

    @Test func reportsRemoteWakeupInGetStatus() {
        #expect(status(of: keyboard) == Data([0, 0]))
        #expect(keyboard.control(Self.feature(0x03), data: Data()) == Data())
        #expect(status(of: keyboard) == Data([0x02, 0]))
        #expect(keyboard.control(Self.feature(0x01), data: Data()) == Data())
        #expect(status(of: keyboard) == Data([0, 0]))

        _ = keyboard.control(Self.feature(0x03), data: Data())
        keyboard.reset()
        #expect(status(of: keyboard) == Data([0, 0]), "a reset clears it")

        _ = keyboard.control(Self.feature(0x03), data: Data())
        _ = keyboard.control(Self.setConfiguration, data: Data())
        #expect(status(of: keyboard) == Data([0x02, 0]), "SET_CONFIGURATION keeps it")
        #expect(keyboard.control(USBSetup(requestType: 0x81, request: 0x00, length: 2), data: Data()) == Data([0, 0]))
    }

    @Test func stallsFeaturesItCannotSet() {
        #expect(keyboard.control(Self.feature(0x03, value: 2), data: Data()) == nil, "TEST_MODE")
        var standard = USBStandardRequests()
        #expect(Self.isStall(standard.handle(Self.feature(0x03), endpoints: [])))
        #expect(Self.isStall(standard.handle(Self.feature(0x01), endpoints: [])))
        guard case .data(let status) = standard.handle(Self.getStatus, endpoints: []) else {
            Issue.record("GET_STATUS stalled")
            return
        }
        #expect(status == Data([0, 0]))
    }

    // USB 2.0 9.1.1.6: a suspended device keeps its address, its configuration and what it has to send.
    @Test func keepsItsReportsAndConfigurationWhileSuspended() {
        let keyboard = configured(armed: false)
        keyboard.setSuspended(true)
        let reports = (1...3).map { USBInput.keyboardReport(modifiers: 0, keys: [UInt8($0 + 3)]) }
        for report in reports {
            keyboard.send(report)
        }
        #expect(keyboard.hasInput)
        #expect(!keyboard.isWaking)
        _ = keyboard.control(Self.feature(0x03), data: Data())
        #expect(keyboard.isWaking)
        #expect(keyboard.control(USBSetup(requestType: 0x80, request: 0x08, length: 1), data: Data()) == Data([1]))

        keyboard.setSuspended(false)
        #expect(!keyboard.isWaking)
        for report in reports {
            #expect(keyboard.transferIn(endpoint: 1, length: 8) == .completed(report))
        }
        #expect(keyboard.transferIn(endpoint: 1, length: 8) == .pending)

        keyboard.setSuspended(true)
        keyboard.reset()
        _ = configured(armed: true)
        keyboard.send(reports[0])
        #expect(!keyboard.isWaking, "a reset ends the suspension")
    }

    // HID 1.11 7.2.1: GET_REPORT answers with the current state and leaves the interrupt pipe's reports as they are, so
    // a guest that asks gets no move twice (ADR-0074).
    @Test func getReportLeavesTheReportsQueued() {
        let tablet = USBHIDDevice(.tablet)
        _ = tablet.control(Self.setConfiguration, data: Data())
        let moves = [DisplayPoint(x: 100, y: 200), DisplayPoint(x: 300, y: 400)].map {
            USBInput.tabletReport($0, width: 1280, height: 800, buttons: 0)
        }
        for move in moves {
            tablet.send(move)
        }

        let current = tablet.control(USBSetup(requestType: 0xA1, request: 0x01, value: 0x0101, length: 8), data: Data())

        #expect(current == moves[1])
        for move in moves {
            #expect(tablet.transferIn(endpoint: 1, length: 8) == .completed(move))
        }
        #expect(tablet.transferIn(endpoint: 1, length: 8) == .pending)
    }

    @Test func saysOnceThatInputWaitsWithoutRemoteWakeup() {
        let keyboard = configured(armed: false)
        let report = USBInput.keyboardReport(modifiers: 0, keys: [0x04])
        keyboard.setSuspended(true)
        for _ in 1...3 {
            keyboard.send(report)
        }
        let line = "OSMates USB Keyboard: input waits; the guest suspended it without remote wakeup"
        #expect(notices.lines.withLock { $0 } == [line])

        keyboard.setSuspended(false)
        keyboard.setSuspended(true)
        keyboard.send(report)
        #expect(notices.lines.withLock { $0 } == [line, line])

        _ = keyboard.control(Self.feature(0x03), data: Data())
        keyboard.setSuspended(false)
        keyboard.setSuspended(true)
        keyboard.send(report)
        #expect(notices.lines.withLock { $0 }.count == 2, "armed, it wakes its port instead")
    }

    // Until the guest takes a report from a full queue.
    @Test func saysOnceThatInputIsLost() {
        let keyboard = configured(armed: false)
        let report = USBInput.keyboardReport(modifiers: 0, keys: [0x04])
        for _ in 0..<USBHIDDevice.queueLimit + 2 {
            keyboard.send(report)
        }
        let line = "OSMates USB Keyboard: input lost; the guest takes none of the reports that wait"
        #expect(notices.lines.withLock { $0 } == [line])

        #expect(keyboard.transferIn(endpoint: 1, length: 8) == .completed(report))
        keyboard.send(report)
        keyboard.send(report)
        #expect(notices.lines.withLock { $0 } == [line, line])
        #expect(keyboard.backlog.waiting == USBHIDDevice.queueLimit && keyboard.backlog.taken == 1)
    }
}
