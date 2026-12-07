import Foundation
import OSMatesApplication
import OSMatesDomain
import OSMatesExpectations
import Synchronization
import Testing

@testable import OSMatesHypervisor

// The tablet's and the mouse's wheels in parts of a notch, the relative mouse's reports, the pinch's Control and the
// turns over three devices (ADR-0113).
extension USBInputTests {
    static func configureAll(_ input: USBInput) {
        for device in [input.keyboard, input.tablet, input.mouse] {
            _ = device.control(USBSetup(requestType: 0x00, request: 0x09, value: 1), data: Data())
        }
    }

    // As Windows sets it: wheel and pan at their maximum.
    static func setFineWheels(_ device: USBHIDDevice, value: UInt8 = 0x05) {
        _ = device.control(
            USBSetup(requestType: 0x21, request: 0x09, value: 0x0302, length: 2), data: Data([2, value]))
    }

    static func drain(_ device: USBHIDDevice) -> [Data] {
        var taken: [Data] = []
        while case .completed(let report) = device.transferIn(endpoint: 1, length: 8) {
            taken.append(report)
        }
        return taken
    }

    // The wheel and pan of the reports after the scroll's move to its point.
    static func wheels(_ reports: [Data]) -> [(Int8, Int8)] {
        reports.dropFirst().map {
            (Int8(bitPattern: $0[USBInput.PointerReport.wheel]), Int8(bitPattern: $0[USBInput.PointerReport.pan]))
        }
    }

    func scrolled(deltaX: Double = 0, deltaY: Double) async throws -> [(Int8, Int8)] {
        try await input.perform(
            [.scroll(at: DisplayPoint(x: 10, y: 10), deltaX: deltaX, deltaY: deltaY, modifiers: [])], width: 800,
            height: 600)
        return Self.wheels(Self.drain(input.tablet))
    }

    // MARK: - Descriptors

    func checkWheels(_ descriptor: HIDDescriptor, _ name: String) throws {
        for usage in [HIDDescriptor.wheel, HIDDescriptor.acPan] {
            let control = try #require(descriptor.field(usage, .input), "\(name) \(usage)")
            #expect(control.collections.last == 2, "\(name): in a logical collection")
            #expect(control.isRelative && control.size == 8 && control.logical == -127...127 && control.reportID == 1)
            #expect(control.physical == 0...0, "\(name): physical goes back to 0 after the multiplier")
            let multipliers = descriptor.fields.filter {
                $0.usages.contains(HIDDescriptor.resolutionMultiplier) && $0.collection == control.collection
            }
            #expect(multipliers.count == 1, "\(name): one multiplier in the control's collection")
            let multiplier = try #require(multipliers.first)
            #expect(multiplier.kind == .feature && multiplier.reportID == 2)
            #expect(multiplier.size == 2 && multiplier.count == 1, "Windows asks for more than 1 bit")
            #expect(multiplier.logical == 0...1 && multiplier.physical == 1...120)
        }
        #expect(descriptor.bits(of: .input, report: 1) == 56, "\(name): report 1 is 8 bytes with its ID")
        #expect(descriptor.bits(of: .feature, report: 2) == 8, "\(name): report 2 is 2 bytes with its ID")
    }

    @Test func tabletDescriptorFollowsMicrosoftsWheelSample() throws {
        let profile = USBHIDDevice.Profile.tablet
        let descriptor = HIDDescriptor(profile.reportDescriptor)
        try checkWheels(descriptor, "tablet")
        let x = try #require(descriptor.field(HIDDescriptor.x, .input))
        #expect(!x.isRelative && x.logical == 0...32767 && x.size == 16)
        #expect(profile.reportLength == 8 && profile.inputReportID == 1 && profile.features == [2: Data([2, 0])])
    }

    @Test func mouseDescriptorIsRelative() throws {
        let profile = USBHIDDevice.Profile.mouse
        let descriptor = HIDDescriptor(profile.reportDescriptor)
        try checkWheels(descriptor, "mouse")
        let x = try #require(descriptor.field(HIDDescriptor.x, .input))
        #expect(x.isRelative && x.logical == -32767...32767 && x.size == 16 && x.count == 2)
        #expect(x.usages == [HIDDescriptor.x, HIDDescriptor.y])
        #expect(profile.subclass == 0 && profile.bootProtocol == 0 && profile.id.product == 0x0006)
        #expect(profile.reportLength == 8 && profile.features == [2: Data([2, 0])])
    }

    // MARK: - Units

    @Test(.timeLimit(.minutes(1))) func theWheelStartsAtWholeDetents() async throws {
        #expect(input.wheelResolution(ofMouse: false) == .whole && input.wheelResolution(ofMouse: true) == .whole)
        #expect(try await scrolled(deltaY: 1).map(\.0) == [-1])
        #expect(try await scrolled(deltaY: 0.25).map(\.0) == [-1])
    }

    @Test(.timeLimit(.minutes(1))) func theGuestsChoiceSetsTheUnit() async throws {
        Self.setFineWheels(input.tablet)
        #expect(input.wheelResolution(ofMouse: false) == USBInput.WheelResolution(vertical: 120, horizontal: 120))

        #expect(try await scrolled(deltaY: 1).map(\.0) == [-120])
        #expect(try await scrolled(deltaY: 0.25).map(\.0) == [-30])
        // scroll_x 50 in a pixel vocabulary is half a notch.
        #expect(try await scrolled(deltaX: 50 / InputAction.pixelsPerNotch, deltaY: 0).map(\.1) == [60])
    }

    @Test func aPartOfAUnitTurnsItByOne() {
        #expect(USBInput.units(0.3, multiplier: 1) == 1)
        #expect(USBInput.units(1.4, multiplier: 1) == 2)
        #expect(USBInput.units(-0.3, multiplier: 1) == -1)
        #expect(USBInput.units(0.001, multiplier: 120) == 1)
        #expect(USBInput.units(1.4, multiplier: 120) == 168)
        let seven = (0..<7).reduce(0.0) { sum, _ in sum + 1.0 / 120 }
        #expect(USBInput.units(seven, multiplier: 120) == 7)
    }

    @Test func wholeNotchesGoOneReportEach() {
        #expect(USBInput.wheelReports(units: -360, multiplier: 120) == [-120, -120, -120])
        #expect(USBInput.wheelReports(units: -150, multiplier: 120) == [-120, -30])
        #expect(USBInput.wheelReports(units: -300, multiplier: 1) == [-127, -127, -46])
        #expect(USBInput.wheelReports(units: 0, multiplier: 120).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func bothAxesShareReports() async throws {
        Self.setFineWheels(input.tablet)

        let wheels = try await scrolled(deltaX: 0.5, deltaY: 2)

        #expect(wheels.map(\.0) == [-120, -120] && wheels.map(\.1) == [60, 0])
    }

    // Bits 0 and 1 are the wheel's multiplier and bits 2 and 3 the pan's, as the descriptor lists them.
    @Test(.timeLimit(.minutes(1))) func eachAxisTakesItsOwnMultiplier() async throws {
        Self.setFineWheels(input.tablet, value: 0x01)
        #expect(input.wheelResolution(ofMouse: false) == USBInput.WheelResolution(vertical: 120, horizontal: 1))
        #expect(try await scrolled(deltaY: 0.25).map(\.0) == [-30])
        #expect(try await scrolled(deltaX: 0.5, deltaY: 0).map(\.1) == [1])

        Self.setFineWheels(input.tablet, value: 0x04)
        #expect(input.wheelResolution(ofMouse: false) == USBInput.WheelResolution(vertical: 1, horizontal: 120))
        #expect(try await scrolled(deltaY: 0.25).map(\.0) == [-1])
        #expect(try await scrolled(deltaX: 0.5, deltaY: 0).map(\.1) == [60])
    }

    // 3 in either field is outside logical 0 to 1.
    @Test(.timeLimit(.minutes(1))) func valuesOutsideTheLogicalRangeAreWhole() async throws {
        Self.setFineWheels(input.tablet, value: 0x0F)

        #expect(input.wheelResolution(ofMouse: false) == .whole)
        #expect(try await scrolled(deltaY: 0.25).map(\.0) == [-1])
    }

    // A guest that takes the tablet's reports as they come, from a thread of its own as a vCPU, looking again a
    // millisecond after it found none: a 1000-notch scroll is the move and 1000 reports.
    @Test(.timeLimit(.minutes(1))) func aThousandNotchesFitTheQueue() async throws {
        let input = USBInput()
        Self.configureAll(input)
        Self.setFineWheels(input.tablet)
        let taken = Mutex<[Data]>([])
        let stopped = Mutex(false)
        Thread {
            while !stopped.withLock({ $0 }) {
                if case .completed(let report) = input.tablet.transferIn(endpoint: 1, length: 8) {
                    taken.withLock { $0.append(report) }
                } else {
                    usleep(1000)
                }
            }
        }.start()
        defer { stopped.withLock { $0 = true } }

        try await input.perform(
            [.scroll(at: DisplayPoint(x: 10, y: 10), deltaX: 0, deltaY: 1000, modifiers: [])], width: 800, height: 600)

        let reports = taken.withLock { $0 }
        #expect(reports.count == 1001)
        #expect(Self.wheels(reports).allSatisfy { $0 == (-120, 0) })
    }

    // MARK: - The relative mouse

    @Test(.timeLimit(.minutes(1))) func aMouseReportCarriesMotionButtonsAndWheel() async throws {
        Self.configureAll(input)
        Self.setFineWheels(input.mouse)

        try await input.perform(MouseReport(deltaX: 5, deltaY: -3, buttons: [.left, .right], wheelY: 0.25))

        #expect(
            Self.drain(input.mouse) == [USBInput.mouseReport(buttons: 3, deltaX: 5, deltaY: -3, wheel: -30, pan: 0)])
        try await input.perform(MouseReport())
        #expect(Self.drain(input.mouse) == [USBInput.mouseReport(buttons: 0)], "at least one report")
    }

    @Test(.timeLimit(.minutes(1))) func motionPastSixteenBitsSplits() async throws {
        Self.configureAll(input)

        try await input.perform(MouseReport(deltaX: 40000, deltaY: -40000))

        #expect(
            Self.drain(input.mouse) == [
                USBInput.mouseReport(buttons: 0, deltaX: 32767, deltaY: -32767),
                USBInput.mouseReport(buttons: 0, deltaX: 7233, deltaY: -7233),
            ])
    }

    // The guest's pointer is no longer where the tablet put it.
    @Test(.timeLimit(.minutes(1))) func mouseMotionForgetsTheTabletsPoint() async throws {
        Self.configureAll(input)
        try await input.perform([.move(to: DisplayPoint(x: 10, y: 10))], width: 800, height: 600)

        try await input.perform(MouseReport(buttons: [.left]))
        #expect(input.pointer == DisplayPoint(x: 10, y: 10), "buttons alone move nothing")
        try await input.perform(MouseReport(deltaX: 1, buttons: [.left]))
        #expect(input.pointer == nil)
    }

    // A Shift-click in a game: the mouse's press waits until the guest took the keyboard's Shift, and the tablet's
    // move until it took the mouse's.
    @Test(.timeLimit(.minutes(1))) func aReportWaitsForBothOtherDevices() async throws {
        let input = USBInput(keyInterval: .zero, idleTimeout: .seconds(30))
        Self.configureAll(input)
        input.keyboard.send(USBInput.keyboardReport(modifiers: 0x02))

        let press = Task { try await input.perform(MouseReport(buttons: [.left])) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(input.mouse.backlog.waiting == 0, "the mouse waits for the keyboard")
        _ = input.keyboard.transferIn(endpoint: 1, length: 8)
        try await eventually(every: .milliseconds(1)) { input.mouse.backlog.waiting > 0 }

        let move = Task { try await input.perform([.move(to: DisplayPoint(x: 1, y: 1))], width: 800, height: 600) }
        try await Task.sleep(for: .milliseconds(50))
        #expect(input.tablet.backlog.waiting == 0, "the tablet waits for the mouse")
        #expect(Self.drain(input.mouse) == [USBInput.mouseReport(buttons: 1)])
        try await press.value
        try await eventually(every: .milliseconds(1)) { input.tablet.backlog.waiting > 0 }
        _ = Self.drain(input.tablet)
        try await move.value
    }

    // MARK: - The pinch

    func zoomed(_ steps: [(Double, Bool)]) async throws -> (keyboard: [Data], tablet: [Data]) {
        for (notches, ends) in steps {
            try await input.zoom(at: DisplayPoint(x: 5, y: 5), notches: notches, ends: ends, width: 800, height: 600)
        }
        return (Self.drain(input.keyboard), Self.drain(input.tablet))
    }

    @Test(.timeLimit(.minutes(1))) func aPinchHoldsControlOnce() async throws {
        Self.configureAll(input)

        let (keyboard, tablet) = try await zoomed([(-0.4, false), (-0.4, false), (-0.2, true)])

        #expect(keyboard == [USBInput.keyboardReport(modifiers: 0x01), USBInput.keyboardReport(modifiers: 0)])
        #expect(tablet.count == 3)
        #expect(tablet.allSatisfy { $0[USBInput.PointerReport.wheel] == 1 && $0[USBInput.PointerReport.pan] == 0 })
    }

    // The tablet's unit, whatever the mouse's.
    @Test(.timeLimit(.minutes(1))) func aPinchTurnsTheTabletsWheel() async throws {
        Self.configureAll(input)
        Self.setFineWheels(input.tablet)

        let (_, tablet) = try await zoomed([(-0.25, true)])

        #expect(tablet.map { Int8(bitPattern: $0[USBInput.PointerReport.wheel]) } == [30])
    }

    // The guest's display shrank under the pinch's point: the end turns no wheel there and lets Control up.
    @Test(.timeLimit(.minutes(1)), arguments: [0.0, -1])
    func aPinchsEndOffTheDisplayLetsControlUp(notches: Double) async throws {
        Self.configureAll(input)
        let point = DisplayPoint(x: 700, y: 500)
        try await input.zoom(at: point, notches: -1, ends: false, width: 800, height: 600)
        _ = Self.drain(input.keyboard)
        _ = Self.drain(input.tablet)

        do {
            try await input.zoom(at: point, notches: notches, ends: true, width: 640, height: 480)
            #expect(notches == 0)
        } catch {
            #expect(notches != 0 && error is InputError)
        }

        #expect(Self.drain(input.keyboard) == [USBInput.keyboardReport(modifiers: 0)])
        #expect(Self.drain(input.tablet).isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aPinchLeavesAControlItDidNotPress() async throws {
        Self.configureAll(input)
        try await input.perform([.keyDown(.rightControl)], width: 800, height: 600)
        _ = Self.drain(input.keyboard)

        let (keyboard, tablet) = try await zoomed([(-1, false), (0, true)])

        #expect(keyboard.isEmpty && tablet.count == 1)
    }

    @Test(.timeLimit(.minutes(1))) func aKeyTakesOverThePinchsControl() async throws {
        Self.configureAll(input)
        _ = try await zoomed([(-1, false)])
        try await input.perform([.keyDown(.control)], width: 800, height: 600)
        _ = Self.drain(input.keyboard)

        let (keyboard, _) = try await zoomed([(0, true)])

        #expect(keyboard.isEmpty, "the pinch's end lets no Control up")
        #expect(input.keyboard.currentReport == USBInput.keyboardReport(modifiers: 0x01))
    }
}
