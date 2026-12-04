import Foundation
import Testing

@testable import OSMatesDomain

// A display's pixel goes to the one absolute tablet over the bounding box of the desktop's outputs, by the layout the
// guest agent reports, and a desktop's point comes back to its display (ADR-0226).
@Suite struct DesktopLayoutTests {
    static func display(
        _ index: Int, x: Int, y: Int, width: Int, height: Int, scale: Double = 1,
        transform: DesktopLayout.Transform = .normal
    ) -> DesktopLayout.Display {
        DesktopLayout.Display(
            display: index, connector: "Virtual-\(index + 1)", x: x, y: y, width: width, height: height,
            scale: scale, transform: transform, primary: index == 0)
    }

    // GNOME at mixed scales: a 2560 x 1600 display at 2 is 1280 x 800 logical, beside a 1920 x 1080 one at 1.
    static let mixed = DesktopLayout(
        desktop: "gnome", units: .logical,
        displays: [
            display(0, x: 0, y: 0, width: 1280, height: 800, scale: 2),
            display(1, x: 1280, y: 0, width: 1920, height: 1080),
        ])

    @Test func mapsEachDisplaysPixelsOverTheBoundingBox() {
        let layout = Self.mixed
        #expect(layout.bounds.map { [$0.x, $0.y, $0.width, $0.height] } == [0, 0, 3200, 1080])
        // Display 0's last pixel is just left of display 1's first, whatever their scales.
        let end = layout.tabletPoint(of: DisplayPoint(x: 2559, y: 0), pixels: (2560, 1600))
        let start = layout.tabletPoint(of: DisplayPoint(x: 0, y: 0, display: 1), pixels: (1920, 1080))
        #expect(end?.x == Int((1279.75 / 3200 * 32767).rounded()))
        #expect(start?.x == Int((1280.5 / 3200 * 32767).rounded()))
        let corner = layout.tabletPoint(of: DisplayPoint(x: 1919, y: 1079, display: 1), pixels: (1920, 1080))
        #expect(corner.map { [$0.x, $0.y] } == [32762, 32752])
        #expect(layout.tabletPoint(of: DisplayPoint(x: 0, y: 0, display: 2), pixels: (1920, 1080)) == nil)
    }

    @Test func takesPixelsAndNegativePlaces() {
        let layout = DesktopLayout(
            desktop: "x11", units: .pixels,
            displays: [
                Self.display(0, x: 0, y: 0, width: 1920, height: 1200),
                Self.display(1, x: -1280, y: 400, width: 1280, height: 800),
            ])
        #expect(layout.bounds.map { [$0.x, $0.y, $0.width, $0.height] } == [-1280, 0, 3200, 1200])
        let left = layout.tabletPoint(of: DisplayPoint(x: 0, y: 0, display: 1), pixels: (1280, 800))
        #expect(left.map { [$0.x, $0.y] } == [5, Int((400.5 / 1200 * 32767).rounded())])
    }

    @Test func turnsAndFlipsTheFramebufferAsWaylandDoes() {
        func corner(_ transform: DesktopLayout.Transform) -> [Int]? {
            let layout = DesktopLayout(
                desktop: "hyprland", units: .logical,
                displays: [Self.display(0, x: 0, y: 0, width: 800, height: 1280, transform: transform)])
            return layout.tabletPoint(of: DisplayPoint(x: 0, y: 0), pixels: (1280, 800)).map {
                [$0.x / 1000, $0.y / 1000]
            }
        }
        // The framebuffer's top left pixel, in thousands of the tablet.
        #expect(corner(.normal) == [0, 0])
        #expect(corner(.rotated90) == [0, 32])
        #expect(corner(.rotated180) == [32, 32])
        #expect(corner(.rotated270) == [32, 0])
        #expect(corner(.flipped) == [32, 0])
        #expect(corner(.flipped90) == [0, 0])
        #expect(corner(.flipped180) == [0, 32])
        #expect(corner(.flipped270) == [32, 32])
        for transform in DesktopLayout.Transform.allCases {
            let (a, b) = transform.output(ofBuffer: 0.25, 0.75)
            let (u, v) = transform.buffer(ofOutput: a, b)
            #expect(abs(u - 0.25) < 1e-9 && abs(v - 0.75) < 1e-9, "\(transform) goes back")
        }
    }

    @Test func aMirroredPairSharesItsRectangle() {
        let layout = DesktopLayout(
            desktop: "x11", units: .pixels,
            displays: [
                Self.display(0, x: 0, y: 0, width: 1920, height: 1200),
                Self.display(1, x: 0, y: 0, width: 1920, height: 1200),
            ])
        let first = layout.tabletPoint(of: DisplayPoint(x: 960, y: 600), pixels: (1920, 1200))
        let second = layout.tabletPoint(of: DisplayPoint(x: 960, y: 600, display: 1), pixels: (1920, 1200))
        #expect(first.map { [$0.x, $0.y] } == second.map { [$0.x, $0.y] })
        #expect(layout.overlapping.count == 1)
        #expect(Self.mixed.overlapping.isEmpty)
    }

    // Hyprland lists the firmware's framebuffer beside the GPU's outputs and spreads the tablet over it too.
    @Test func anotherOutputWidensTheBoundingBox() throws {
        var layout = DesktopLayout(
            desktop: "hyprland", units: .logical,
            displays: [
                Self.display(0, x: 0, y: 0, width: 1440, height: 900, scale: 2),
                Self.display(1, x: 1440, y: 0, width: 1440, height: 900, scale: 2),
            ])
        layout.others = [DesktopLayout.Area(x: 2880, y: 0, width: 800, height: 600)]
        #expect(layout.bounds.map { [$0.x, $0.y, $0.width, $0.height] } == [0, 0, 3680, 900])
        let point = layout.tabletPoint(of: DisplayPoint(x: 720, y: 450, display: 1), pixels: (2880, 1800))
        #expect(point?.x == Int((1800.25 / 3680 * 32767).rounded()))
        #expect(layout.displayPoint(atDesktop: 3000, 10, pixels: { _ in (2880, 1800) }) == nil, "on no display")
        let decoded = try JSONDecoder().decode(DesktopLayout.self, from: JSONEncoder().encode(layout))
        #expect(decoded == layout)
        let plain = try JSONSerialization.jsonObject(with: JSONEncoder().encode(Self.mixed)) as? [String: Any]
        #expect(plain?["others"] == nil, "none, none written")
    }

    @Test func mapsADesktopPointBackToItsDisplay() {
        let layout = Self.mixed
        let pixels: (Int) -> (width: Int, height: Int)? = { [0: (2560, 1600), 1: (1920, 1080)][$0] }
        #expect(layout.displayPoint(atDesktop: 640, 400, pixels: pixels) == DisplayPoint(x: 1280, y: 800))
        #expect(layout.displayPoint(atDesktop: 1290, 10, pixels: pixels) == DisplayPoint(x: 10, y: 10, display: 1))
        #expect(layout.displayPoint(atDesktop: 100, 1000, pixels: pixels) == nil, "below display 0")
    }

    @Test func aRootBoxGoesToTheDisplayUnderItsCentre() {
        let layout = DesktopLayout(
            desktop: "x11", units: .pixels,
            displays: [
                Self.display(0, x: 0, y: 0, width: 1920, height: 1200),
                Self.display(1, x: 1920, y: 0, width: 1280, height: 800),
            ])
        let pixels: (Int) -> (width: Int, height: Int)? = { [0: (1920, 1200), 1: (1280, 800)][$0] }
        let box = layout.box(ofRoot: ElementBox(x: 2000, y: 100, width: 200, height: 50), pixels: pixels)
        #expect(box == ElementBox(x: 80, y: 100, width: 200, height: 50, display: 1))
        let across = layout.box(ofRoot: ElementBox(x: 1900, y: 0, width: 100, height: 20), pixels: pixels)
        #expect(across == ElementBox(x: 0, y: 0, width: 80, height: 20, display: 1), "cut to the display")
        #expect(layout.box(ofRoot: ElementBox(x: 2000, y: 1000, width: 10, height: 10), pixels: pixels) == nil)
    }

    @Test func refusesAReportOfOtherPortsOrPlaces() {
        let connected: Set<Int> = [0, 1]
        #expect((try? Self.mixed.checked(connected: connected)) != nil)
        func refused(_ change: (inout DesktopLayout) -> Void) -> Bool {
            var layout = Self.mixed
            change(&layout)
            return (try? layout.checked(connected: connected)) == nil
        }
        #expect(refused { $0.displays[1].display = 0 }, "a port twice")
        #expect(refused { $0.displays[1].display = 2 }, "a port without a monitor")
        #expect(refused { $0.displays.removeFirst() }, "without display 0")
        #expect(refused { $0.displays[1].width = 0 })
        #expect(refused { $0.displays[1].x = 65_000 }, "past the bounds")
        #expect(refused { $0.displays[1].scale = .nan })
        #expect(refused { $0.displays[1].connector = "Virtual 2" })
        #expect(refused { $0.desktop = "" })
        #expect(refused { $0.displays = [] })
        #expect(refused { $0.others = [DesktopLayout.Area(x: 0, y: 0, width: 0, height: 10)] })
        #expect(refused { $0.others = [DesktopLayout.Area(x: 65_000, y: 0, width: 800, height: 600)] })
        #expect(refused { $0.others = Array(repeating: DesktopLayout.Area(x: 0, y: 0, width: 8, height: 8), count: 9) })
    }

    // The engine's guess before the agent: X.Org's one framebuffer at its CRTCs' places, else a row.
    @Test func guessesFromTheScanouts() {
        let shared = DesktopLayout.guessed(from: [
            ScanoutPlacement(display: 1, resource: 7, x: 1920, y: 0, width: 1280, height: 800),
            ScanoutPlacement(display: 0, resource: 7, x: 0, y: 0, width: 1920, height: 1200),
        ])
        #expect(shared?.displays.map { [$0.display, $0.x, $0.y] } == [[0, 0, 0], [1, 1920, 0]])
        let row = DesktopLayout.guessed(from: [
            ScanoutPlacement(display: 0, resource: 1, x: 0, y: 0, width: 1920, height: 1200),
            ScanoutPlacement(display: 2, resource: 2, x: 0, y: 0, width: 1280, height: 800),
        ])
        #expect(row?.displays.map { [$0.display, $0.x, $0.y] } == [[0, 0, 0], [2, 1920, 0]])
        #expect(
            DesktopLayout.guessed(from: [ScanoutPlacement(display: 1, resource: 1, x: 0, y: 0, width: 8, height: 8)])
                == nil)
    }

    @Test func aPointOnDisplay0IsEncodedAsBefore() throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        let plain = try encoder.encode(DisplayPoint(x: 1, y: 2))
        #expect(String(decoding: plain, as: UTF8.self) == #"{"x":1,"y":2}"#)
        let other = DisplayPoint(x: 1, y: 2, display: 3)
        #expect(try JSONDecoder().decode(DisplayPoint.self, from: try JSONEncoder().encode(other)) == other)
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode(DisplayPoint.self, from: Data(#"{"x":1,"y":2,"display":4}"#.utf8))
        }
        #expect(other.description == "(1, 2) on display 3")
    }

    @Test func checksEachPointAgainstItsDisplay() throws {
        let sizes: (Int) -> (width: Int, height: Int)? = { [0: (1920, 1200), 1: (1280, 800)][$0] }
        try InputAction.click(at: DisplayPoint(x: 1279, y: 0, display: 1), button: .left, count: 1, modifiers: [])
            .validate(sizes: sizes)
        #expect(
            throws: InputError.pointOutsideDisplay(DisplayPoint(x: 1280, y: 0, display: 1), width: 1280, height: 800)
        ) {
            try InputAction.move(to: DisplayPoint(x: 1280, y: 0, display: 1)).validate(sizes: sizes)
        }
        #expect(throws: InputError.displayNotShown(2)) {
            try InputAction.move(to: DisplayPoint(x: 0, y: 0, display: 2)).validate(sizes: sizes)
        }
        let drag = InputAction.drag(
            path: [DisplayPoint(x: 0, y: 0), DisplayPoint(x: 5, y: 5, display: 1)], button: .left, modifiers: [])
        #expect(drag.displays == [0, 1])
        #expect(
            InputError.displayLayoutUnknown(1).description
                == "Display 1 takes the pointer once the guest agent reports the desktop's layout.",
            "counted from 0, as --display and display are")
    }

    // A frame is of its call's first point's display; a drag may end elsewhere.
    @Test func aFrameKeepsItsCallOnItsDisplay() throws {
        let epoch = DisplayEpoch(rawValue: 7)
        let shown = DisplayState(frame: FrameID(epoch: epoch, number: 3), width: 1920, height: 1200)
        let frame = FrameID(epoch: epoch, number: 1)
        let drag = InputAction.drag(
            path: [DisplayPoint(x: 0, y: 0), DisplayPoint(x: 5, y: 5, display: 1)], button: .left, modifiers: [])
        try InputAction.check([drag], against: frame, shown: shown)
        let elsewhere = [
            InputAction.move(to: DisplayPoint(x: 0, y: 0)), .move(to: DisplayPoint(x: 0, y: 0, display: 1)),
        ]
        #expect(throws: InputError.self) { try InputAction.check(elsewhere, against: frame, shown: shown) }
        #expect(
            InputAction.frameDisplay(of: [.press(Keystroke(.a)), .move(to: DisplayPoint(x: 0, y: 0, display: 2))]) == 2)
    }

    @Test func saysWhyAMachineHasOneDisplay() {
        let of = DisplayCountAvailability.of
        #expect(of(.hypervisor, .linux, true) == .offered)
        #expect(of(.hypervisor, .windows, true) == .oneDisplay(.windows))
        #expect(of(.hypervisor, .freeBSD, true) == .oneDisplay(.freeBSD))
        #expect(of(.virtualization, .macOS, true) == .oneDisplay(.macOS))
        #expect(of(.virtualization, .linux, true) == .oneDisplay(.linuxOnVirtualization))
        #expect(of(.hypervisor, .linux, false) == .oneDisplay(.noDisplay))
        #expect(OneDisplayReason.macOS.description == "Apple Virtualization gives a macOS machine one display.")
        #expect(OneDisplayReason.windows.description == "Windows' display driver draws one display.")
    }
}
