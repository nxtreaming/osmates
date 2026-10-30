import AppKit
import CoreGraphics
import OSMatesApplication
import OSMatesDomain
import Synchronization
import Testing

@testable import OSMatesHypervisor

// 1280 by 800 in a 640 by 400 view at (100, 200) on a screen 1000 points high: the centre is (420, 600) globally.
@MainActor @Suite(.timeLimit(.minutes(1))) struct FramebufferPointerTests {
    final class Handed: Sendable {
        let inputs = Mutex<[WindowInput]>([])
    }

    // Each device's wheel is whole until the guest sets its multiplier.
    final class GuestState: Sendable {
        let cursor = Mutex<DisplayPoint?>(nil)
        let fineTablet = Mutex(false)
        let fineMouse = Mutex(false)

        func isFine(ofMouse: Bool) -> Bool {
            ofMouse ? fineMouse.withLock { $0 } : fineTablet.withLock { $0 }
        }

        func setFineWheels(_ fine: Bool) {
            fineTablet.withLock { $0 = fine }
            fineMouse.withLock { $0 = fine }
        }
    }

    // The Mac's pointer as the view moves it, and the order of the calls.
    @MainActor final class Pointer {
        var location: CGPoint? = CGPoint(x: 50, y: 60)
        var warps: [CGPoint] = []
        var associations: [Bool] = []
        var hides = 0
        var unhides = 0
        var calls: [String] = []

        var mac: MacPointer {
            MacPointer(
                location: { self.location },
                warp: {
                    self.warps.append($0)
                    self.calls.append("warp")
                },
                associate: {
                    self.associations.append($0)
                    self.calls.append("associate \($0)")
                },
                hide: {
                    self.hides += 1
                    self.calls.append("hide")
                },
                unhide: {
                    self.unhides += 1
                    self.calls.append("unhide")
                }, primaryScreenHeight: { 1000 })
        }
    }

    let handed = Handed()
    let guest = GuestState()
    let pointer = Pointer()
    let dropped = Dropped()

    @MainActor final class Dropped {
        var drops: [(files: [URL], point: DisplayPoint)] = []
    }
    let scanout = MachineDisplayTests.Scanout()
    let display: MachineDisplay
    let view: FramebufferView
    let window: NSWindow

    init() {
        let memory = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        display = MachineDisplay(ramfb: Ramfb(memory: GuestMemory(base: 0x4000_0000, size: 4096, pointer: memory)))
        display.attach(scanout)
        display.scale = 2
        let (handed, guest, dropped) = (handed, guest, dropped)
        view = FramebufferView(
            display: display, input: { input in handed.inputs.withLock { $0.append(input) } },
            wheelResolution: { ofMouse in
                guest.isFine(ofMouse: ofMouse) ? USBInput.WheelResolution(vertical: 120, horizontal: 120) : .whole
            },
            guestCursor: { guest.cursor.withLock { $0 } }, macPointer: pointer.mac,
            dropFiles: { files, point in dropped.drops.append((files, point)) })
        window = NSWindow(
            contentRect: NSRect(x: 100, y: 200, width: 640, height: 400), styleMask: [.borderless], backing: .buffered,
            defer: false)
        window.contentView = view
        present(width: 1280, height: 800)
    }

    func present(width: Int, height: Int) {
        scanout.shape.withLock { $0 = (width, height) }
        scanout.enabled.withLock { $0 = true }
        scanout.frames.withLock { $0 += 1 }
        display.gpuPresented(width: width, height: height, isDrawn: true)
        view.followFramebuffer()
    }

    var inputs: [WindowInput] {
        handed.inputs.withLock { $0 }
    }

    func clearInputs() {
        handed.inputs.withLock { $0 = [] }
    }

    // A move with the deltas AppKit hands a disconnected cursor's events, positive right and down; Core Graphics keeps
    // whole points.
    func move(_ deltaX: Int64, _ deltaY: Int64, type: CGEventType = .mouseMoved) throws -> NSEvent {
        let made = try #require(
            CGEvent(
                mouseEventSource: nil, mouseType: type, mouseCursorPosition: CGPoint(x: 420, y: 600),
                mouseButton: .left))
        made.setIntegerValueField(.mouseEventDeltaX, value: deltaX)
        made.setIntegerValueField(.mouseEventDeltaY, value: deltaY)
        return try #require(NSEvent(cgEvent: made))
    }

    func button(_ type: NSEvent.EventType) throws -> NSEvent {
        try #require(
            NSEvent.mouseEvent(
                with: type, location: NSPoint(x: 320, y: 200), modifierFlags: [], timestamp: 0,
                windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
    }

    // A continuous scroll of whole points, with the trackpad's phases as Core Graphics numbers them.
    func scroll(_ deltaY: Int32, phase: Int64 = 0, momentum: Int64 = 0) throws -> NSEvent {
        let made = try #require(
            CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 2, wheel1: deltaY, wheel2: 0, wheel3: 0))
        made.setIntegerValueField(.scrollWheelEventIsContinuous, value: 1)
        made.setIntegerValueField(.scrollWheelEventScrollPhase, value: phase)
        made.setIntegerValueField(.scrollWheelEventMomentumPhase, value: momentum)
        return try #require(NSEvent(cgEvent: made))
    }

    static func near(_ point: CGPoint?, _ x: CGFloat, _ y: CGFloat) -> Bool {
        point.map { abs($0.x - x) < 0.5 && abs($0.y - y) < 0.5 } ?? false
    }

    static func exactly(_ point: CGPoint?, _ x: CGFloat, _ y: CGFloat) -> Bool {
        point.map { abs($0.x - x) < 0.01 && abs($0.y - y) < 0.01 } ?? false
    }

    static func mouse(_ report: MouseReport) -> WindowInput {
        .pointer(.mouse(report))
    }

    static func zoom(_ point: DisplayPoint, _ notches: Double, ends: Bool) -> WindowInput {
        .pointer(.zoom(at: point, notches: notches, ends: ends))
    }

    // The main queue delivers the window's notifications.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(50))
    }

    // MARK: - Scrolling and pinching

    @Test func aTrackpadScrollGoesInUnitsAtThePixel() {
        guest.setFineWheels(true)
        let point = DisplayPoint(x: 10, y: 10)

        view.scroll(deltaX: 0, deltaY: -1, isPrecise: true, phase: .began, at: point)
        view.scroll(deltaX: 0, deltaY: -4, isPrecise: true, phase: .changed, at: point)
        view.scroll(deltaX: 0, deltaY: -10, isPrecise: true, phase: [], at: point)

        let units: [Double] = [1, 5, 12]
        let expected = units.map { WindowInput.action(.scroll(at: point, deltaX: 0, deltaY: $0 / 120, modifiers: [])) }
        #expect(inputs == expected, "100 points a notch, momentum's included")
    }

    // AppKit's scrolling deltas, not its line deltas; the phase, not the momentum's, starts a gesture, so the part of a
    // unit carries into the momentum: the sixth point makes the twelfth unit and its 2.
    @Test func scrollEventsAndTheirMomentumGoInUnits() throws {
        guest.fineMouse.withLock { $0 = true }
        _ = view.holdPointer(true)

        for event in [
            try scroll(-1, phase: 1), try scroll(-1, phase: 2), try scroll(0, phase: 4), try scroll(-1, momentum: 1),
            try scroll(-1, momentum: 2), try scroll(-1, momentum: 2), try scroll(0, momentum: 3),
        ] {
            view.scrollWheel(with: event)
        }

        let units: [Double] = [1, 1, 1, 1, 2]
        #expect(inputs == units.map { Self.mouse(MouseReport(wheelY: $0 / 120)) })
    }

    // The tablet's unit while free, the mouse's while held.
    @Test func eachDeviceScrollsInItsOwnUnit() {
        let point = DisplayPoint(x: 10, y: 10)
        guest.fineTablet.withLock { $0 = true }
        view.scroll(deltaX: 0, deltaY: -50, isPrecise: true, phase: .began, at: point)
        _ = view.holdPointer(true)
        view.scroll(deltaX: 0, deltaY: -50, isPrecise: true, phase: .began, at: nil)
        view.scroll(deltaX: 0, deltaY: -50, isPrecise: true, phase: .changed, at: nil)

        #expect(
            inputs == [
                .action(.scroll(at: point, deltaX: 0, deltaY: 0.5, modifiers: [])), Self.mouse(MouseReport(wheelY: 1)),
            ])

        clearInputs()
        _ = view.holdPointer(false)
        guest.fineTablet.withLock { $0 = false }
        guest.fineMouse.withLock { $0 = true }
        view.scroll(deltaX: 0, deltaY: -50, isPrecise: true, phase: .began, at: point)
        _ = view.holdPointer(true)
        view.scroll(deltaX: 0, deltaY: -50, isPrecise: true, phase: .began, at: nil)

        #expect(inputs == [Self.mouse(MouseReport(wheelY: 0.5))])
    }

    @Test func aPinchSendsZoomStepsAndEnds() {
        let point = DisplayPoint(x: 10, y: 10)

        view.pinch(magnification: 0.1, phase: .began, at: point)
        view.pinch(magnification: 0.1, phase: .changed, at: point)
        view.pinch(magnification: 0, phase: .ended, at: DisplayPoint(x: 99, y: 99))

        #expect(inputs == [Self.zoom(point, -1, ends: false), Self.zoom(point, 0, ends: true)])
    }

    @Test func aPinchTurnsTheTabletsWheelWhateverTheMouses() {
        let point = DisplayPoint(x: 10, y: 10)
        guest.fineMouse.withLock { $0 = true }
        view.pinch(magnification: 0.1, phase: .began, at: point)
        #expect(inputs.isEmpty, "half a notch of a whole wheel")

        guest.setFineWheels(false)
        guest.fineTablet.withLock { $0 = true }
        view.pinch(magnification: 0.1, phase: .began, at: point)
        #expect(inputs == [Self.zoom(point, -0.5, ends: false)])
    }

    @Test func aPinchEndsWhenTheWindowResignsKey() async throws {
        let point = DisplayPoint(x: 10, y: 10)
        view.pinch(magnification: 0.2, phase: .began, at: point)

        NotificationCenter.default.post(name: NSWindow.didResignKeyNotification, object: window)
        try await settle()

        #expect(inputs == [Self.zoom(point, -1, ends: false), Self.zoom(point, 0, ends: true)])
    }

    @Test func aPinchEndsWhenCancelledHeldOrOutOfTheWindow() {
        let point = DisplayPoint(x: 10, y: 10)
        let ends: [(FramebufferView) -> Void] = [
            { $0.pinch(magnification: 0, phase: .cancelled, at: nil) }, { _ = $0.holdPointer(true) },
            { $0.window?.contentView = nil },
        ]
        for (index, end) in ends.enumerated() {
            window.contentView = view
            _ = view.holdPointer(false)
            clearInputs()
            view.pinch(magnification: 0.2, phase: .began, at: point)

            end(view)

            #expect(inputs == [Self.zoom(point, -1, ends: false), Self.zoom(point, 0, ends: true)], "\(index)")
        }
    }

    @Test func noPinchWhileHeld() {
        _ = view.holdPointer(true)

        view.pinch(magnification: 0.4, phase: .began, at: DisplayPoint(x: 10, y: 10))

        #expect(inputs.isEmpty)
    }

    // MARK: - Holding the pointer

    @Test func holdingWarpsHidesAndDisconnectsOnce() {
        #expect(view.holdPointer(true) && view.holdsPointer)
        #expect(view.holdPointer(true))

        #expect(pointer.warps.count == 1 && Self.near(pointer.warps.first, 420, 600), "\(pointer.warps)")
        #expect(pointer.associations == [false] && pointer.hides == 1 && pointer.unhides == 0)
    }

    // 1280 by 800 in 800 by 400 points: 640 by 400 between bars 80 wide, half a point a pixel. The guest's pixel
    // (100, 50) is at (80 + 100.5 / 2, 200 + (800 - 50.5) / 2) in the window; a pixel off the display is the edge's.
    @Test(
        arguments: zip(
            [DisplayPoint(x: 100, y: 50), DisplayPoint(x: 5000, y: 900)],
            [CGPoint(x: 230.25, y: 425.25), CGPoint(x: 819.75, y: 799.75)]))
    func theEndWarpsToTheGuestsCursor(cursor: DisplayPoint, warp: CGPoint) {
        view.setFrameSize(NSSize(width: 800, height: 400))
        guest.cursor.withLock { $0 = cursor }
        _ = view.holdPointer(true)

        #expect(view.holdPointer(false) && !view.holdsPointer)

        #expect(pointer.warps.count == 2 && Self.exactly(pointer.warps.last, warp.x, warp.y), "\(pointer.warps)")
        #expect(pointer.associations == [false, true] && pointer.unhides == 1)
    }

    // The pointer moves before it follows the mouse again, so macOS holds it still for no moment after.
    @Test func theEndWarpsBeforeItAssociates() {
        _ = view.holdPointer(true)
        _ = view.holdPointer(false)

        #expect(pointer.calls == ["warp", "associate false", "hide", "warp", "associate true", "unhide"])
    }

    @Test func theEndWarpsToTheSavedPointWithoutAGuestCursor() {
        _ = view.holdPointer(true)
        _ = view.holdPointer(false)

        #expect(pointer.warps.last == CGPoint(x: 50, y: 60))
    }

    // 1280 by 800 in 800 by 400 points: 640 by 400, between bars 80 wide.
    @Test func aResizeWhileHeldWarpsToTheNewCentre() {
        _ = view.holdPointer(true)

        view.setFrameSize(NSSize(width: 800, height: 400))

        #expect(Self.near(pointer.warps.last, 500, 600), "\(pointer.warps)")
    }

    @Test func aGuestModeChangeWhileHeldWarps() {
        _ = view.holdPointer(true)
        let warps = pointer.warps.count

        present(width: 1024, height: 768)

        #expect(pointer.warps.count == warps + 1 && Self.near(pointer.warps.last, 420, 600))
    }

    @Test func aWindowMoveWhileHeldWarps() async throws {
        _ = view.holdPointer(true)

        window.setFrameOrigin(NSPoint(x: 300, y: 200))
        NotificationCenter.default.post(name: NSWindow.didMoveNotification, object: window)
        try await settle()

        #expect(Self.near(pointer.warps.last, 620, 600), "\(pointer.warps)")
    }

    // 1280 by 800 in 512 by 320 points: 2.5 pixels a point, the image's centre at (356, 640), where the hold starts.
    @Test func movesWhileHeldAreMouseReportsInGuestPixels() throws {
        view.setFrameSize(NSSize(width: 512, height: 320))
        pointer.location = CGPoint(x: 356, y: 640)
        _ = view.holdPointer(true)

        view.mouseMoved(with: try move(3, 1))
        view.mouseMoved(with: try move(1, 1))
        view.mouseMoved(with: try move(0, -2))

        let expected = [
            MouseReport(deltaX: 7, deltaY: 2), MouseReport(deltaX: 3, deltaY: 3), MouseReport(deltaX: 0, deltaY: -5),
        ].map(Self.mouse)
        #expect(inputs == expected, "halves carried; a move up is negative")
    }

    // macOS adds the warp from (50, 60) to the centre, (370, 540), to the next move's deltas.
    @Test func theHoldsWarpIsNoMotion() throws {
        _ = view.holdPointer(true)

        view.mouseMoved(with: try move(373, 541))
        view.mouseMoved(with: try move(1, 1))

        #expect(
            inputs == [Self.mouse(MouseReport(deltaX: 6, deltaY: 2)), Self.mouse(MouseReport(deltaX: 2, deltaY: 2))])
    }

    // The resize's warp to (500, 600) adds (80, 0) to what the hold's added.
    @Test func warpsBeforeAMoveAddUp() throws {
        _ = view.holdPointer(true)
        view.setFrameSize(NSSize(width: 800, height: 400))

        view.mouseMoved(with: try move(451, 541))

        view.setFrameSize(NSSize(width: 640, height: 400))
        view.mouseMoved(with: try move(-80 + 2, 0))

        #expect(inputs == [Self.mouse(MouseReport(deltaX: 2, deltaY: 2)), Self.mouse(MouseReport(deltaX: 4))])
    }

    @Test func buttonsWhileHeldCarryNoPoint() throws {
        _ = view.holdPointer(true)

        view.mouseDown(with: try button(.leftMouseDown))
        view.rightMouseDown(with: try button(.rightMouseDown))
        view.mouseUp(with: try button(.leftMouseUp))
        view.rightMouseUp(with: try button(.rightMouseUp))

        let buttons: [Set<MouseButton>] = [[.left], [.left, .right], [.right], []]
        #expect(inputs == buttons.map { Self.mouse(MouseReport(buttons: $0)) })
    }

    @Test func scrollsWhileHeldGoToTheMouse() {
        guest.setFineWheels(true)
        _ = view.holdPointer(true)

        view.scroll(deltaX: -50, deltaY: 0, isPrecise: true, phase: .began, at: nil)

        #expect(inputs == [Self.mouse(MouseReport(wheelX: 0.5))])
    }

    @Test func noDragsOffTheViewWhileHeld() throws {
        pointer.location = CGPoint(x: 420, y: 600)
        _ = view.holdPointer(true)
        view.mouseDown(with: try button(.leftMouseDown))
        clearInputs()

        view.mouseDragged(with: try move(-1000, 0, type: .leftMouseDragged))

        let expected = [Self.mouse(MouseReport(deltaX: -2000, buttons: [.left]))]
        #expect(inputs == expected, "motion only, no drag off the view")
    }

    @Test func noDropsWhileHeld() throws {
        let dragging = Dragging(files: [URL(filePath: #filePath)], at: NSPoint(x: 320, y: 200))
        defer { dragging.draggingPasteboard.releaseGlobally() }
        #expect(view.draggingUpdated(dragging) == .copy, "a drop is taken while free")

        _ = view.holdPointer(true)

        #expect(view.draggingUpdated(dragging) == [] && !view.performDragOperation(dragging))
        #expect(dropped.drops.isEmpty)
        _ = view.holdPointer(false)
        #expect(view.performDragOperation(dragging))
        #expect(dropped.drops.map(\.point) == [DisplayPoint(x: 640, y: 400)])
    }

    @Test func leavingTheWindowEndsTheHold() {
        _ = view.holdPointer(true)

        window.contentView = nil

        #expect(!view.holdsPointer && pointer.associations == [false, true] && pointer.unhides == 1)
    }

    @Test func noHoldWithoutADisplay() {
        let memory = UnsafeMutableRawPointer.allocate(byteCount: 4096, alignment: 4096)
        let empty = MachineDisplay(ramfb: Ramfb(memory: GuestMemory(base: 0x4000_0000, size: 4096, pointer: memory)))
        let lone = FramebufferView(display: empty, input: { _ in }, macPointer: pointer.mac)
        window.contentView = lone

        #expect(!lone.holdPointer(true) && !lone.holdsPointer)
        #expect(pointer.warps.isEmpty && pointer.hides == 0 && pointer.associations.isEmpty)
    }

    @Test func theEndLetsTheMousesButtonsUp() throws {
        _ = view.holdPointer(true)
        view.otherMouseDown(with: try button(.otherMouseDown).withButton(2))
        clearInputs()

        _ = view.holdPointer(false)

        #expect(inputs == [Self.mouse(MouseReport())])
    }
}

// A drag of files over the view, which only reads its pasteboard and location.
@MainActor private final class Dragging: NSObject, NSDraggingInfo {
    let draggingPasteboard = NSPasteboard.withUniqueName()
    let draggingLocation: NSPoint
    var draggingFormation = NSDraggingFormation.default
    var animatesToDestination = false
    var numberOfValidItemsForDrop = 1

    init(files: [URL], at location: NSPoint) {
        draggingLocation = location
        super.init()
        draggingPasteboard.writeObjects(files.map { $0 as NSURL })
    }

    var draggingDestinationWindow: NSWindow? { nil }
    var draggingSourceOperationMask: NSDragOperation { .copy }
    var draggedImageLocation: NSPoint { draggingLocation }
    nonisolated var draggedImage: NSImage? { nil }
    var draggingSource: Any? { nil }
    var draggingSequenceNumber: Int { 1 }
    var springLoadingHighlight: NSSpringLoadingHighlight { .none }

    func slideDraggedImage(to screenPoint: NSPoint) {}

    func enumerateDraggingItems(
        options enumOpts: NSDraggingItemEnumerationOptions, for view: NSView?, classes classArray: [AnyClass],
        searchOptions: [NSPasteboard.ReadingOptionKey: Any],
        using block: @escaping (NSDraggingItem, Int, UnsafeMutablePointer<ObjCBool>) -> Void
    ) {}

    func resetSpringLoading() {}
}

extension NSEvent {
    fileprivate func withButton(_ number: Int64) throws -> NSEvent {
        let copy = try #require(cgEvent?.copy())
        copy.setIntegerValueField(.mouseEventButtonNumber, value: number)
        return try #require(NSEvent(cgEvent: copy))
    }
}
