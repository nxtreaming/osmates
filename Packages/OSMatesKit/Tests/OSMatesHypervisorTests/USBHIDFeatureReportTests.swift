import Foundation
import OSMatesDomain
import Testing

@testable import OSMatesHypervisor

// GET_REPORT and SET_REPORT by report type and ID (HID 1.11, 7.2.1 and 7.2.2): the tablet's and the mouse's feature
// report 2 holds their wheels' Resolution Multipliers (ADR-0113).
extension USBHIDDeviceTests {
    static func getReport(type: UInt16, id: UInt16, length: UInt16 = 8) -> USBSetup {
        USBSetup(requestType: 0xA1, request: 0x01, value: type << 8 | id, length: length)
    }

    static func setReport(type: UInt16, id: UInt16, length: UInt16) -> USBSetup {
        USBSetup(requestType: 0x21, request: 0x09, value: type << 8 | id, length: length)
    }

    static func configured(_ profile: USBHIDDevice.Profile) -> USBHIDDevice {
        let device = USBHIDDevice(profile)
        _ = device.control(setConfiguration, data: Data())
        return device
    }

    @Test func getReportAnswersByTypeAndID() {
        let tablet = Self.configured(.tablet)
        let report = USBInput.tabletReport(
            DisplayPoint(x: 10, y: 20), width: 100, height: 100, buttons: 1, wheel: -30, pan: 60)
        tablet.send(report)

        var still = report
        still[USBInput.PointerReport.wheel] = 0
        still[USBInput.PointerReport.pan] = 0
        #expect(tablet.control(Self.getReport(type: 1, id: 1), data: Data()) == still)
        #expect(tablet.control(Self.getReport(type: 3, id: 2), data: Data()) == Data([2, 0]))
        #expect(tablet.control(Self.getReport(type: 3, id: 3), data: Data()) == nil)
        #expect(tablet.control(Self.getReport(type: 2, id: 0), data: Data()) == nil)
        #expect(tablet.control(Self.getReport(type: 1, id: 2), data: Data()) == nil)
        let keyboard = Self.configured(.keyboard)
        keyboard.send(USBInput.keyboardReport(modifiers: 2, keys: [4]))
        #expect(
            keyboard.control(Self.getReport(type: 1, id: 0), data: Data())
                == USBInput.keyboardReport(modifiers: 2, keys: [4]))
    }

    // Windows' smooth scrolling: 21 09 02 03 00 00 02 00 with 02 05.
    @Test func setReportStoresAKnownFeatureReport() {
        for profile in [USBHIDDevice.Profile.tablet, .mouse] {
            let device = Self.configured(profile)
            #expect(device.control(Self.setReport(type: 3, id: 2, length: 2), data: Data([2, 5])) == Data())
            #expect(device.control(Self.getReport(type: 3, id: 2), data: Data()) == Data([2, 5]), "\(profile.name)")
            #expect(device.feature(2) == Data([2, 5]))
        }
    }

    @Test func setReportStallsAnUnknownIDOrLength() {
        let tablet = Self.configured(.tablet)
        #expect(tablet.control(Self.setReport(type: 3, id: 3, length: 2), data: Data([3, 5])) == nil)
        #expect(tablet.control(Self.setReport(type: 3, id: 2, length: 1), data: Data([2])) == nil)
        #expect(tablet.control(Self.setReport(type: 3, id: 2, length: 3), data: Data([2, 5, 0])) == nil)
        #expect(tablet.control(Self.setReport(type: 3, id: 2, length: 2), data: Data([5, 5])) == nil)
        #expect(tablet.control(Self.setReport(type: 2, id: 0, length: 1), data: Data([1])) == nil)
        #expect(tablet.feature(2) == Data([2, 0]))
    }

    @Test func theKeyboardsLEDsStillSet() {
        let keyboard = Self.configured(.keyboard)
        #expect(keyboard.control(Self.setReport(type: 2, id: 0, length: 1), data: Data([0b10])) == Data())
        #expect(keyboard.output == Data([0b10]))
        #expect(keyboard.control(Self.setReport(type: 3, id: 0, length: 1), data: Data([0])) == nil)
    }

    // A reset starts at whole detents again, as Microsoft asks devices to ship.
    @Test func resetPutsTheFeatureReportsBack() {
        let tablet = Self.configured(.tablet)
        _ = tablet.control(Self.setReport(type: 3, id: 2, length: 2), data: Data([2, 5]))

        tablet.reset()

        #expect(tablet.feature(2) == Data([2, 0]))
    }

    @Test func savedStateKeepsTheFeatureReports() throws {
        let mouse = Self.configured(.mouse)
        _ = mouse.control(Self.setReport(type: 3, id: 2, length: 2), data: Data([2, 5]))

        let restored = USBHIDDevice(.mouse)
        try restored.restore(mouse.capture())

        #expect(restored.control(Self.getReport(type: 3, id: 2), data: Data()) == Data([2, 5]))
    }

    @Test func aRestoreRefusesAFeatureReportOfAnotherLength() throws {
        let tablet = Self.configured(.tablet)
        guard case .hid(var saved) = tablet.capture() else {
            Issue.record("not a HID device's state")
            return
        }
        for features in [[UInt8(2): Data([2, 5, 0])], [2: Data([3, 5])], [3: Data([3, 5])], [:]] {
            saved.features = features
            #expect(throws: HypervisorError.self) { try USBHIDDevice(.tablet).restore(.hid(saved)) }
        }
    }

    // A relative field in a report the guest asks for is motion since the last report: none.
    @Test func getReportGivesNoMotion() {
        let mouse = Self.configured(.mouse)
        mouse.send(USBInput.mouseReport(buttons: 1, deltaX: 25, deltaY: -7, wheel: 1, pan: -1))

        #expect(
            mouse.control(Self.getReport(type: 1, id: 1), data: Data()) == USBInput.mouseReport(buttons: 1),
            "buttons stay, motion and wheels are 0")
        #expect(
            mouse.transferIn(endpoint: 1, length: 8)
                == .completed(
                    USBInput.mouseReport(
                        buttons: 1, deltaX: 25, deltaY: -7, wheel: 1, pan: -1)))
    }
}
